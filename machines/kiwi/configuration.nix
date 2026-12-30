{
  nixos-hardware,
  lib,
  pkgs,
  config,
  mics-skills,
  ...
}:
{
  hardware.xpadneo.enable = true;

  imports = [
    ./ollama-local.nix
    ./disko-config-btrfs.nix
    # ./framework.nix
    nixos-hardware.nixosModules.framework-amd-ai-300-series
  ];

  # Skill CLIs on the system PATH so agents on this host can shell out to them
  # as plain binaries (nothing here registers structured skills).
  environment.systemPackages = [
    pkgs.pi
    pkgs.curl
    pkgs.jq
    pkgs.incus.client
    mics-skills.packages.${pkgs.stdenv.hostPlatform.system}.db-cli
  ];

  # `boltctl`, to authorize Thunderbolt docs (e.g. lenovo dock)
  services.hardware.bolt.enable = true;

  # Trust all thunderbolt devices
  # boot.kernelParams = [ "thunderbolt.host_reset=0" ];
  # services.udev.extraRules = ''
  #   ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{authorized}=="0", ATTR{authorized}="1"
  # '';

  hardware = {
    fw-fanctrl.enable = true;
    rtl-sdr.enable = true;
    amdgpu.opencl.enable = true;
    xone.enable = true;
  };

  networking.hostName = "kiwi";

  # Unattended LUKS unlock via the Tang server on the OpenWrt router, only when
  # on USB-C ethernet (no WiFi in the initrd). Undocked boots fall back to the
  # passphrase after the short network timeout.
  pinpox.services.tang-unlock = {
    enable = true;
    interface = "en*";
    kernelModules = [
      "r8152" # Framework ethernet card, most Realtek USB-C adapters
      "cdc_ether"
      "cdc_ncm"
      "ax88179_178a"
    ];
    waitOnlineTimeout = 20;
  };

  # Games
  programs.steam.enable = true;
  programs.gamemode.enable = true;
  programs.gamescope = {
    enable = true;
    # Nested gamescope gives its Xwayland libxkbcommon's default keymap (plain
    # US) instead of sway's, so games see QWERTY. Seed it with sway's layout.
    env =
      let
        variant = config.home-manager.users.pinpox.pinpox.programs.sway.keyboardVariant;
      in
      {
        XKB_DEFAULT_LAYOUT = "us";
      }
      // lib.optionalAttrs (variant != "") { XKB_DEFAULT_VARIANT = variant; };
  };
  home-manager.users.pinpox.pinpox.programs.games.enable = true;

  # For dual-boot
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.grub.efiInstallAsRemovable = lib.mkForce false;

  # Enable aarch64 emulation for cross-building ARM images
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # Remap Caps Lock to Esc and vice versa
  services.udev.extraHwdb = ''
    evdev:atkbd:dmi:*
      KEYBOARD_KEY_3a=esc      # Caps Lock -> Esc
      KEYBOARD_KEY_01=capslock # Esc -> Caps Lock
  '';
}
