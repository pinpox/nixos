inputs: flake-self: pinpox-utils:
let
  # Pass flake inputs to overlay so we can use the sources pinned in flake.lock
  # instead of having to keep sha256 hashes in each package for src
  inherit inputs;

  # Pass flake itself, so we can build woodpecker-pipeline and manual
  inherit flake-self;
in
self: super: {

  manual = super.callPackage ../packages/manual {
    inherit inputs;
    inherit pinpox-utils;
    inherit flake-self;
  };

  woodpecker-pipeline = super.callPackage ../packages/woodpecker-pipeline {
    inherit inputs;
    inherit flake-self;
  };

  # Override unfree src with flake input
  # ndi = super.ndi.overrideAttrs (old: {
  #   src = inputs.ndi-linux;
  #   unpackPhase = ''
  #     echo y | $src;
  #     sourceRoot="NDI SDK for Linux";
  #   '';
  # });

  # TODO remove when fixed upsteam
  zynaddsubfx = super.zynaddsubfx.overrideAttrs (old: {
    CXXFLAGS = [
      # GCC 13: error: 'uint8_t' does not name a type
      "-include cstdint"
    ];
  });

  # Lets several YubiKeys share one identity: absent serials are skipped
  # instead of prompting (and hanging non-interactive callers like clan).
  # TODO: remove once str4d/age-plugin-yubikey#229 is merged and released.
  # Set (not appended) so a doubly-applied overlay does not patch twice.
  age-plugin-yubikey = super.age-plugin-yubikey.overrideAttrs {
    patches = [ ./age-plugin-yubikey-skip-not-found.patch ];
  };

  # Stalwart 1.1.1 (modules/mail), until nixos-unstable has stalwart_1.
  stalwart_1_1 = self.callPackage ../packages/stalwart {
    rocksdb = self.callPackage ../packages/stalwart/rocksdb.nix { };
  };

  # Bulwark >= 1.18 is needed for Stalwart 1.x: 1.14 asks CalendarEvent/get for
  # recurrenceOverrides together with utcStart/utcEnd, which 1.x rejects, so
  # calendars fail to load and subscription refreshes re-create existing UIDs.
  # TODO: drop once nixpkgs has bulwark >= 1.18.
  bulwark = super.bulwark.overrideAttrs (
    finalAttrs: old: {
      version = "1.23.0";
      src = old.src.override {
        tag = finalAttrs.version;
        hash = "sha256-xYlduKAQCMTosWBXDFX0Q+HzvDvEEASTnmuOy6hhKJY=";
      };
      npmDeps = self.fetchNpmDeps {
        name = "${finalAttrs.pname}-${finalAttrs.version}-npm-deps";
        inherit (finalAttrs) src;
        hash = "sha256-GsA6N+JI9t4vK7x+RYEGtHB0raLNdXfSVNyJ6PrxO1I=";
      };
    }
  );

  # thelounge from the fork (flake input thelounge): disableUpdateCheck, as
  # the startup update check crashes thelounge when its history load blocks
  # the event loop (got retry bug), and proxyAuthHeader, to sign in the user
  # caddy-pocketid authenticated (Remote-User).
  # TODO remove when merged https://github.com/thelounge/thelounge/pull/5159
  # TODO remove when merged https://github.com/thelounge/thelounge/pull/5192
  thelounge = super.thelounge.overrideAttrs (
    finalAttrs: old: {
      version = "4.6.0-pre.2-unstable-${builtins.substring 0 8 inputs.thelounge.lastModifiedDate}";
      src = inputs.thelounge;
      offlineCache = super.fetchYarnDeps {
        yarnLock = "${finalAttrs.src}/yarn.lock";
        hash = "sha256-esMecXPOqmm+REO3vmDEo9dyLEhrsNgNrCypcJJ+rjM=";
      };
      # The service worker followed redirects of page loads itself, so after the
      # Pocket ID login the app was shown under /oauth2/callback with all assets
      # missing.
      patches = old.patches ++ [ ./thelounge-service-worker-redirect.patch ];
    }
  );

  # To override packages from master input do:
  # pamixer = inputs.nixpkgs-master.legacyPackages."${super.system}".pamixer;

  # intel-graphics-compiler =
  #   inputs.nixpkgs-master.legacyPackages."${super.system}".intel-graphics-compiler;

  # Override tpm2-pytss from master for all python versions
  # https://github.com/NixOS/nixpkgs/issues/417992
  # python3 = super.python3.override {
  #   packageOverrides = python-self: python-super: {
  #     tpm2-pytss = inputs.nixpkgs-master.legacyPackages."${super.system}".python3Packages.tpm2-pytss;
  #   };
  # };
  #

  inherit (inputs.llm-agents.packages.${super.stdenv.hostPlatform.system})
    pi
    openspec
    claude-code
    but
    # gitbutler
    omp
    herdr
    herdr-app
    herdr-core
    crit
    ;

  # claude-desktop self-downloads generic-linux binaries at runtime (claude-code
  # CLI, uv) and execs them; run the app inside an FHS user namespace so their
  # hardcoded /lib64 interpreter path resolves without system-wide nix-ld.
  # TODO https://github.com/numtide/llm-agents.nix/pull/8629
  claude-desktop =
    let
      inner = inputs.llm-agents.packages.${super.stdenv.hostPlatform.system}.claude-desktop;
    in
    super.buildFHSEnv {
      name = "claude-desktop";
      targetPkgs = pkgs: [
        inner
        pkgs.stdenv.cc.cc.lib
        pkgs.libglvnd
        pkgs.mesa
        pkgs.libgbm
        pkgs.vulkan-loader
      ];
      runScript = "claude-desktop";
      extraInstallCommands = ''
        ln -s ${inner}/share $out/share
      '';
    };

  # TODO: Remove once merged upstream in nixpkgs
  groups-relay = super.callPackage ../packages/groups-relay { };

  # Example package, used only for tests
  hello-custom = super.callPackage ../packages/hello-custom { };
  # river-luatile = super.callPackage ../packages/river-luatile { };
  fritzbox_exporter = super.callPackage ../packages/fritzbox_exporter { };
  mqtt2prometheus = super.callPackage ../packages/mqtt2prometheus { };
  garmin-personal-mcp = super.callPackage ../packages/garmin-personal-mcp { };
  langmail-mcp = super.callPackage ../packages/langmail-mcp { };
  # Custom packages. Will be made available on all machines and used where
  # needed.
  smartmon-script = super.callPackage ../packages/smartmon-script { };
  noctalia-askpass = super.callPackage ../packages/noctalia-askpass { };
  machine-report = super.callPackage ../packages/machine-report { };
  config-hash = super.callPackage ../packages/config-hash { };

  # fooyin bumped to 0.13.1 with dev headers, so out-of-tree plugins build
  fooyin = super.callPackage ../packages/fooyin { inherit (super) fooyin; };
  foonic = self.callPackage ../packages/foonic { };
  fooyin-with-plugins = self.callPackage ../packages/fooyin/with-plugins.nix { };
  fooyin-foonic = self.fooyin-with-plugins.override { plugins = [ self.foonic ]; };

  # Builder for NixOS Incus VM images as a single package (metadata + qcow2),
  # with sshd + pinpox keys baked in. Passed by value to the @pinpox/incus
  # `localImages` setting. `pkgs.mkIncusVmImage { modules = [ ... ]; }`.
  mkIncusVmImage = super.callPackage ../packages/incus-vm-image {
    inherit (inputs) pinpox-keys;
  };

  # FreeCAD workbench addon (chat panel + MCP server), loaded via the freecad
  # home-manager module
  freecad-ai = super.callPackage ../packages/freecad-ai { inherit inputs; };

  # Use custom neovim in standalone flake
  pinpox-neovim = inputs.pinpox-neovim.packages.${super.stdenv.hostPlatform.system}.pinpox-neovim;

  # ZSH plugins
  zsh-abbrev-alias = super.callPackage ../packages/zsh-abbrev-alias { inputs = inputs; };
  zsh-colored-man-pages = super.callPackage ../packages/zsh-colored-man-pages { inputs = inputs; };
  zsh-async = super.callPackage ../packages/zsh-async { inputs = inputs; };

}
