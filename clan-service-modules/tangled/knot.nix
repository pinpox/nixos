{ settings }:
{
  config,
  pkgs,
  tangled,
  ...
}:
{
  imports = [ tangled.nixosModules.knot-rs ];

  # 32 random bytes, standard base64, as knot-server expects in
  # KNOT_MASTER_KEY. Losing it makes the sealed signing key unreadable.
  clan.core.vars.generators."tangled-knot" = {
    files.envfile = { };
    runtimeInputs = [ pkgs.coreutils ];
    script = ''
      echo "KNOT_MASTER_KEY=$(head -c 32 /dev/urandom | base64 -w0)" > "$out"/envfile
    '';
  };

  services.tangled.knot-rs = {
    enable = true;
    # Opens sshPort; the HTTP surface is loopback-only behind Caddy.
    openFirewall = true;
    # tangled's fenix toolchain links with its bundled rust-lld, bypassing the
    # Nix ld wrapper, so knot-server gets no RUNPATH for the now dynamically
    # linked system libzstd/aws-lc and fails to start (and to validate config).
    # TODO: remove once tangled links knot-server with the Nix linker.
    package = tangled.packages.${pkgs.stdenv.hostPlatform.system}.knot-rs.overrideAttrs (old: {
      postFixup = (old.postFixup or "") + ''
        patchelf --add-rpath ${
          pkgs.lib.makeLibraryPath [
            pkgs.zstd
            pkgs.aws-lc
          ]
        } $out/bin/knot-server
      '';
    });
    environmentFile = config.clan.core.vars.generators."tangled-knot".files.envfile.path;
    settings = {
      server = {
        hostname = settings.host;
        admins = [ settings.owner ];
        listen_addr = "127.0.0.1:${toString settings.port}";
        ssh_listen_addr = "[::]:${toString settings.sshPort}";
      };
      atproto.plc_directory = "https://plc.directory";
      contact.email = settings.contactEmail;
      lfs.store_path = "/var/lib/knot/lfs";
      # SHA-1 so repos can be mirrored from (and pushed to) GitHub; SHA-256
      # repos can't exchange history with SHA-1 hosts. Only affects new repos.
      git.object_format = "sha1";
      homepage.path = "${pkgs.replaceVars ./homepage.html {
        inherit (settings) owner host handle;
        sshPort = toString settings.sshPort;
        logo = builtins.readFile ../../modules/pinpox-web/page/logo.svg;
        # Same favicon as pinpox.com, inlined: the knot serves only this page.
        favicon = "data:image/svg+xml,${pkgs.lib.escapeURL (builtins.readFile ../../modules/pinpox-web/page/favicon.svg)}";
      }}";
      # Caddy replaces X-Forwarded-For with the client address.
      xrpc = {
        trusted_proxy_header = "x-forwarded-for";
        trusted_proxies = [ "127.0.0.1" ];
      };
    };
  };

  services.caddy = {
    enable = true;
    # Caddy auto-handles WebSocket upgrades for the /events endpoint.
    # Paths with their own `handle` (index.nix: /repos.json) win over this.
    virtualHosts = {
      "${settings.host}".extraConfig = ''
        handle {
          reverse_proxy 127.0.0.1:${toString settings.port}
        }
      '';
    }
    # Temporary (302) so browsers don't cache it, in case an alias ever
    # serves the knot itself.
    // pkgs.lib.genAttrs settings.redirectFrom (_: {
      extraConfig = ''
        redir https://${settings.host}{uri} 302
      '';
    });
  };
}
