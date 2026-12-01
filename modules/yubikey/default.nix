{
  config,
  pkgs,
  lib,
  age-plugin-picohsm,
  passage-secret-service,
  ...
}:
with lib;
let
  cfg = config.pinpox.defaults.yubikey;

  pkcs11Provider = "${pkgs.opensc}/lib/opensc-pkcs11.so";

  # Succeeds once the plugged-in token exposes the key certified in
  # yubikey-ssh-cert.pub. Other smart cards (e.g. a YubiKey only used for
  # age) must not trigger a PIN prompt. pcscd may need a moment to pick up a
  # freshly plugged reader, hence the retries.
  sshTokenPresent = pkgs.writeShellApplication {
    name = "ssh-token-present";
    runtimeInputs = [
      pkgs.openssh
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      want=$(ssh-keygen -lf ${../../home-manager/modules/ssh/yubikey-ssh-cert.pub} | cut -d' ' -f2)
      for _ in 1 2 3 4 5; do
        if ssh-keygen -D ${pkcs11Provider} 2>/dev/null | ssh-keygen -lf - 2>/dev/null | grep -qF " $want "; then
          exit 0
        fi
        sleep 1
      done
      echo "no token with SSH key $want present" >&2
      exit 1
    '';
  };

  # The PIN prompt is noctalia's askpass panel. At login this unit starts
  # together with noctalia, so wait for its IPC before ssh-add asks.
  # A cancelled prompt makes ssh-add send an empty PIN, which ssh-agent takes
  # as "skip login" and still reports "Card added" for a key that cannot sign.
  # So test a signature and drop the key again if it fails.
  sshTokenAdd = pkgs.writeShellApplication {
    name = "ssh-token-add";
    runtimeInputs = [
      pkgs.openssh
      pkgs.noctalia
      pkgs.coreutils
    ];
    text = ''
      for _ in $(seq 30); do
        if noctalia msg status >/dev/null 2>&1; then break; fi
        sleep 1
      done
      # Drop a provider left over from a previous plug-in before re-adding.
      ssh-add -e ${pkcs11Provider} 2>/dev/null || true
      ssh-add -s ${pkcs11Provider}
      if ! ssh-add -T ${../../home-manager/modules/ssh/yubikey-ssh.pub}; then
        ssh-add -e ${pkcs11Provider} || true
        echo "token key loaded but cannot sign (PIN prompt cancelled?)" >&2
        exit 1
      fi
    '';
  };

  # ssh-agent cannot ask for the PIN again once its PKCS#11 session dies: a
  # touch timed out (the 9A key has a cached touch policy), the card was reset
  # (e.g. by ykman) or pcscd went away. Signing then fails until the key is
  # reloaded. Watch for that and reload, which prompts for the PIN once. Only
  # an active unit holds a key that was working; failures logged while it
  # loads (its own sign check) or before a reload finished belong to that
  # load and are skipped.
  sshAgentRecover = pkgs.writeShellApplication {
    name = "ssh-agent-pkcs11-recover";
    runtimeInputs = [
      pkgs.systemd
      pkgs.coreutils
    ];
    text = ''
      reloaded=0
      journalctl --user --follow --lines=0 --output=short-unix --unit=ssh-agent.service |
        while read -r ts _ msg; do
          case $msg in
            *"C_Sign failed"* | *"pkcs11_get_key failed"*) ;;
            *) continue ;;
          esac
          [ "''${ts%.*}" -gt "$reloaded" ] || continue
          systemctl --user is-active --quiet ssh-agent-pkcs11.service || continue
          echo "ssh-agent lost the token session, reloading the key"
          systemctl --user restart ssh-agent-pkcs11.service || true
          reloaded=$(date +%s)
        done
    '';
  };

  # Upstream pcscd.service has Requires=polkit.service, so every
  # nixos-rebuild switch that restarts polkit (on any system.path change)
  # stops pcscd and kills ssh-agent's open card session. pcscd only asks
  # polkit per client connection, so a soft dependency is enough.
  pcscdPackage = pkgs.symlinkJoin {
    name = "pcsclite-soft-polkit";
    paths = [ pkgs.pcscliteWithPolkit ];
    postBuild = ''
      unit=$out/lib/systemd/system/pcscd.service
      rm $unit
      sed 's/^Requires=polkit.service$/Wants=polkit.service/' \
        ${pkgs.pcscliteWithPolkit}/lib/systemd/system/pcscd.service > $unit
      grep -q '^Wants=polkit.service$' $unit
    '';
    meta.mainProgram = "pcscd";
  };

  # ssh-agent proxy that shows a notification while a signature waits for a
  # touch: the YubiKey LED is easy to miss. The agent protocol is one response
  # per request on a connection, so a sign request not answered within DELAY
  # is waiting for the token. A cached touch answers well before that.
  sshAgentTouchNotify =
    pkgs.writers.writePython3Bin "ssh-agent-touch-notify"
      {
        # Store paths make long lines.
        flakeIgnore = [ "E501" ];
      }
      ''
        import asyncio
        import socket
        import struct
        import sys

        BACKEND = sys.argv[1]
        SIGN_REQUEST = 13
        DELAY = 0.5


        async def read_msg(reader):
            header = await reader.readexactly(4)
            (length,) = struct.unpack(">I", header)
            return header + await reader.readexactly(length)


        async def touch_notification(done):
            try:
                await asyncio.wait_for(done.wait(), DELAY)
                return
            except TimeoutError:
                pass
            proc = await asyncio.create_subprocess_exec(
                "${pkgs.libnotify}/bin/notify-send",
                "--print-id",
                "--app-name=ssh-agent",
                "--icon=security-high",
                "--urgency=critical",
                "Touch your YubiKey",
                "An SSH signature is waiting for a touch",
                stdout=asyncio.subprocess.PIPE,
            )
            out, _ = await proc.communicate()
            await done.wait()
            notification = out.decode().strip()
            if notification:
                proc = await asyncio.create_subprocess_exec(
                    "${pkgs.systemd}/bin/busctl",
                    "--user",
                    "call",
                    "org.freedesktop.Notifications",
                    "/org/freedesktop/Notifications",
                    "org.freedesktop.Notifications",
                    "CloseNotification",
                    "u",
                    notification,
                    stdout=asyncio.subprocess.DEVNULL,
                )
                await proc.wait()


        async def handle(client_reader, client_writer):
            agent_writer = None
            try:
                agent_reader, agent_writer = await asyncio.open_unix_connection(BACKEND)
                while True:
                    request = await read_msg(client_reader)
                    agent_writer.write(request)
                    await agent_writer.drain()
                    done = asyncio.Event()
                    notification = None
                    if len(request) > 4 and request[4] == SIGN_REQUEST:
                        notification = asyncio.create_task(touch_notification(done))
                    try:
                        response = await read_msg(agent_reader)
                    finally:
                        done.set()
                    client_writer.write(response)
                    await client_writer.drain()
                    if notification:
                        await notification
            except (asyncio.IncompleteReadError, OSError):
                pass
            finally:
                client_writer.close()
                if agent_writer:
                    agent_writer.close()


        async def main():
            # Socket activation: systemd passes the listening socket as fd 3.
            listener = socket.socket(fileno=3)
            server = await asyncio.start_unix_server(handle, sock=listener)
            await server.serve_forever()


        asyncio.run(main())
      '';
in
{

  options.pinpox.defaults.yubikey.enable = mkEnableOption "yubikey defaults";

  config = mkIf cfg.enable {

    # OpenSC PIN caching (per process)
    # environment.etc."opensc.conf".text = ''
    #   app default {
    #     framework pkcs15 {
    #       use_pin_caching = true;
    #       pin_cache_counter = 10;
    #       pin_cache_ignore_user_consent = true;
    #     }
    #   }
    # '';

    services.pcscd = {
      enable = true;
      package = pcscdPackage;
    };

    # Allow pcscd access for SSH sessions (not just graphical)
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.debian.pcsc-lite.access_pcsc" ||
            action.id == "org.debian.pcsc-lite.access_card") {
          return polkit.Result.YES;
        }
      });
    '';

    environment.systemPackages = [
      age-plugin-picohsm.packages.${pkgs.stdenv.hostPlatform.system}.default
      pkgs.age
      pkgs.rage
      pkgs.age-plugin-yubikey
      pkgs.opensc
      pkgs.keyutils
      pkgs.yubikey-manager
    ];

    environment.sessionVariables = {
      PICOHSM_ASKPASS = "${
        age-plugin-picohsm.packages.${pkgs.stdenv.hostPlatform.system}.default
      }/bin/picohsm-askpass";
      PICOHSM_ASKPASS_BACKEND = lib.getExe pkgs.noctalia-askpass;
      # rage prompts for age plugin PINs (age-plugin-yubikey) via pinentry.
      PINENTRY_PROGRAM = "${pkgs.noctalia-askpass}/bin/pinentry-noctalia";
      # Several YubiKeys hold the same age identity, so ~/.config/age/identities
      # lists one stub per key. Skip the ones that are not plugged in instead of
      # prompting for them; the prompt loop hangs forever under clan/passage,
      # which capture the plugin's stdio. Needs the overlay patch.
      AGE_PLUGIN_YUBIKEY_SKIP_NOT_FOUND = "1";
      # passage delegates to the binary named here; rage honors
      # PINENTRY_PROGRAM, the Go age only prompts on a TTY.
      PASSAGE_AGE = "rage";
    };

    security.tpm2.enable = true;
    security.tpm2.pkcs11.enable = true; # expose /run/current-system/sw/lib/libtpm2_pkcs11.so
    security.tpm2.pkcs11.package = pkgs.tpm2-pkcs11-esapi;
    security.tpm2.tctiEnvironment.enable = true; # TPM2TOOLS_TCTI and TPM2_PKCS11_TCTI env variables
    users.users.pinpox.extraGroups = [ config.security.tpm2.tssGroup ]; # tss group has access to TPM devices

    programs.ssh.startAgent = true;
    # OpenSSH 10.2+ uses comma-separated list (not colon) for -P whitelist
    programs.ssh.agentPKCS11Whitelist = "${config.security.tpm2.pkcs11.package}/lib/libtpm2_pkcs11.so,${pkcs11Provider}";

    # ssh-agent listens behind ssh-agent-touch-notify, which takes over the
    # usual %t/ssh-agent (SSH_AUTH_SOCK) and forwards everything.
    systemd.user.services.ssh-agent.serviceConfig = {
      ExecStartPre = lib.mkForce "${pkgs.coreutils}/bin/rm -f %t/ssh-agent-backend";
      ExecStart = lib.mkForce "${config.programs.ssh.package}/bin/ssh-agent -P ${config.programs.ssh.agentPKCS11Whitelist} -a %t/ssh-agent-backend";
    };
    systemd.user.sockets.ssh-agent-touch-notify = {
      description = "SSH agent socket (notifies when the YubiKey waits for a touch)";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "%t/ssh-agent" ];
    };
    systemd.user.services.ssh-agent-touch-notify = {
      description = "SSH agent proxy that notifies when the YubiKey waits for a touch";
      requires = [ "ssh-agent.service" ];
      after = [ "ssh-agent.service" ];
      serviceConfig.ExecStart = "${lib.getExe sshAgentTouchNotify} %t/ssh-agent-backend";
    };

    # ssh-agent logs in to the token once, at `ssh-add -s`, and keeps that
    # PKCS#11 session forever. Once the token is unplugged the session is gone
    # (C_Sign fails with CKR_TOKEN_NOT_PRESENT) and ssh-agent never reopens it
    # or asks for the PIN again. So follow the token instead: smartcard.target
    # is reached when a CCID reader appears and stopped when the last one is
    # removed (StopWhenUnneeded), which loads the key with a PIN prompt on
    # plug-in and drops it on removal. graphical-session.target covers a token
    # that is already plugged in at login; Requisite keeps the smartcard.target
    # trigger that fires before the graphical session exists from prompting.
    systemd.user.services.ssh-agent-pkcs11 = {
      description = "Load the hardware token's SSH key into ssh-agent";
      wantedBy = [
        "smartcard.target"
        "graphical-session.target"
      ];
      partOf = [
        "smartcard.target"
        "graphical-session.target"
      ];
      requisite = [ "graphical-session.target" ];
      after = [
        "graphical-session.target"
        "ssh-agent.service"
      ];
      requires = [ "ssh-agent.service" ];
      environment = {
        SSH_AUTH_SOCK = "%t/ssh-agent";
        SSH_ASKPASS = lib.getExe pkgs.noctalia-askpass;
        SSH_ASKPASS_REQUIRE = "force";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecCondition = lib.getExe sshTokenPresent;
        ExecStart = lib.getExe sshTokenAdd;
        ExecStop = "-${pkgs.openssh}/bin/ssh-add -e ${pkcs11Provider}";
      };
    };

    systemd.user.services.ssh-agent-pkcs11-recover = {
      description = "Reload the hardware token's SSH key when ssh-agent loses it";
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        ExecStart = lib.getExe sshAgentRecover;
        Restart = "always";
        RestartSec = 5;
      };
    };

    # The YubiKey LED is easy to miss when it waits for a touch. PIV signatures
    # are covered by ssh-agent-touch-notify; this covers FIDO2/U2F (e.g.
    # WebAuthn in a background browser tab) and OpenPGP.
    programs.yubikey-touch-detector.enable = true;

    # services.yubikey-agent.enable = false;
    services.udev.packages = [ pkgs.yubikey-personalization ];

    systemd.user.services.passage-secret-service = {
      description = "passage-backed D-Bus Secret Service";
      partOf = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      wantedBy = [ "graphical-session.target" ];
      # The daemon execs `passage` from PATH; passage runs $PASSAGE_AGE (rage),
      # which needs the age plugins for the hardware-token identities.
      path = [
        pkgs.passage
        pkgs.rage
        pkgs.age-plugin-yubikey
        age-plugin-picohsm.packages.${pkgs.stdenv.hostPlatform.system}.default
      ];
      serviceConfig = {
        Type = "simple";
        ExecStart =
          lib.getExe
            passage-secret-service.packages.${pkgs.stdenv.hostPlatform.system}.passage-secret-service;
        Restart = "on-failure";
        RestartSec = 3;
      };
    };
  };
}
