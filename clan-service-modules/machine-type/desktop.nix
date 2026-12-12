{
  config,
  pkgs,
  lib,
  nur,
  flake-self,
  wl-harmonograph,
  home-manager,
  ...
}:
{

  imports = [
    ./nextcloud-desktop.nix
    home-manager.nixosModules.home-manager
  ];

  services.fwupd.enable = true;
  services.acpid.enable = true;
  services.upower.enable = true;

  # Compressed swap in RAM
  zramSwap.enable = true;

  programs.mosh.enable = true;

  # Enable networkmanager
  networking.networkmanager.enable = true;

  # Often hangs
  systemd.services = {
    NetworkManager-wait-online.enable = lib.mkForce false;
    systemd-networkd-wait-online.enable = lib.mkForce false;
  };

  hardware.keyboard.qmk.enable = true;

  services.udev.packages = [
    # pkgs.via
    pkgs.qmk-udev-rules # For QMK/Via
    pkgs.libsigrok # For pulseview
  ];

  # DON'T set useGlobalPackages! It's not necessary in newer
  # home-manager versions and does not work with configs using
  # nixpkgs.config`
  home-manager.useUserPackages = true;

  # Backup files before overwriting them with home-manager
  home-manager.backupFileExtension = "hm-backup";

  # Pass all flake inputs to home-manager modules aswell so we can use them
  # there.
  # home-manager.extraSpecialArgs = flake-self.inputs;
  home-manager.extraSpecialArgs = {
    inherit
      wl-harmonograph
      flake-self
      nur
      ;

    # Pass system configuration (top-level "config") to home-manager modules,
    # so we can access it's values for conditional statements. Writing is NOT possible!
    system-config = config;
  };

  nixpkgs.overlays = [
    nur.overlays.default
    flake-self.overlays.default
  ];

  # TODO parametrize the username
  home-manager.users.pinpox = flake-self.homeConfigurations.desktop;

  # Hardware accelleration
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  pinpox = {
    defaults = {
      bluetooth.enable = true;
      environment.enable = true;
      storagebox = {
        enable = true;
        mountOnAccess = true;
      };
      fonts.enable = true;
      locale.enable = true;
      locale.automatic-timezone = true;
      networking.enable = true;
      nix.enable = true;
      sound.enable = true;
      zsh.enable = true;
      yubikey.enable = true;
      lvm-grub.enable = true;
      # home-manager.enable = true;
      # home-manager.configuration = flake-self.homeConfigurations.desktop;
    };

    services = {

      unbound-desktop.enable = false;

      wayland.enable = true;
      openssh.enable = true;

      restic-client = {
        enable = true;
        backup-paths-onsite = [
          "/home/pinpox/Notes"
          "/home/pinpox"
          "/home/pinpox/.mozilla/firefox/pinpox/places.sqlite"
          # "*/.local/share/password-store"
          # "*/.passage"
          # "*/.gnupg"
          # "*/.ssh"
        ];
        backup-paths-offsite = [
          "/home/pinpox/.mozilla/firefox/pinpox/places.sqlite"
          "/home/pinpox/Notes"
          "/home/pinpox"
        ];

      };
    };
  };

  # List packages installed in system profile. To search, run:
  # $ nix search wget

  environment.systemPackages = with pkgs; [

    # irc-announce irc.hackint.org 6697 testbot992 '#lounge-rocks2' 1 "test2"
    # pkgs.nur.repos.mic92.irc-announce

    firefox
    openspec
    herdr-app
    herdr-core # provides `hc`

    gcc
    comma
    acpi
    arandr
    binutils
    file
    git
    gnumake
    killall
    lm_sensors
    pinpox-neovim
    nixpkgs-review
    nix-init
    nix-update
    nodejs
    ripgrep
    time
    usbutils
    wget
  ];

  services.logind.settings.Login.RuntimeDirectorySize = "20G";

  boot = {
    # Use GRUB2 as EFI boot loader.
    loader.grub.useOSProber = true;
    tmp.useTmpfs = false;
    # Recover from PMTU black holes (paths that drop large packets without
    # sending ICMP "fragmentation needed") for segments we send.
    kernel.sysctl."net.ipv4.tcp_mtu_probing" = 1;
  };

  # Mobile hotspots and captive WiFi often silently drop packets above ~1300
  # bytes while still advertising a 1500 path MTU, so TLS handshakes and
  # downloads stall. Advertise an MSS that keeps incoming segments within the
  # 1280 byte IPv6 minimum MTU on wireless links. Costs <1% throughput.
  # Incus (and anything else) may switch the host to nftables, where iptables
  # extraCommands are rejected, so pick the matching backend.
  networking.nftables.tables.wifi-mss-clamp = lib.mkIf config.networking.nftables.enable {
    family = "inet";
    content = ''
      chain postrouting {
        type filter hook postrouting priority mangle; policy accept;
        oifname "wl*" meta nfproto ipv4 tcp flags & (syn | rst) == syn tcp option maxseg size set 1240
        oifname "wl*" meta nfproto ipv6 tcp flags & (syn | rst) == syn tcp option maxseg size set 1220
      }
    '';
  };
  networking.firewall =
    let
      clamp4 = "POSTROUTING -o wl+ -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240";
      clamp6 = "POSTROUTING -o wl+ -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220";
      # The mangle table survives firewall reloads, so delete before adding.
      remove = ''
        while iptables -t mangle -D ${clamp4} 2>/dev/null; do :; done
        while ip6tables -t mangle -D ${clamp6} 2>/dev/null; do :; done
      '';
    in
    lib.mkIf (!config.networking.nftables.enable) {
      extraCommands = remove + ''
        iptables -t mangle -A ${clamp4}
        ip6tables -t mangle -A ${clamp6}
      '';
      extraStopCommands = remove;
    };

  programs.dconf.enable = true;

  # For user-space mounting things like smb:// and ssh:// in thunar etc. Dbus
  # is required.
  services.gvfs = {
    enable = true;
    # Default package does not support all protocols. Use the full-featured
    # gnome version
    package = lib.mkForce pkgs.gnome.gvfs;
  };
}
