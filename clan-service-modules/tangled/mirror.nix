{ settings }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = settings.mirror;
  mirror = pkgs.writers.writePython3Bin "tangled-mirror" {
    flakeIgnore = [
      "E501" # long lines
      "E126" # continuation indent
      "W503" # line break before binary operator
    ];
  } (builtins.readFile ./mirror.py);
in
lib.mkIf cfg.enable {
  # atproto app password of the owner account (bsky.app → Settings → Privacy
  # and security → App passwords). Creates repos on the knot, writes their
  # declaration records and mints the push tokens.
  clan.core.vars.generators."tangled-mirror" = {
    files.app-password = { };
    prompts.app-password = {
      type = "hidden";
      persist = true;
      description = "atproto app password for ${settings.handle} (Tangled GitHub mirror)";
    };
  };

  systemd.services.tangled-mirror = {
    description = "Mirror public GitHub repositories of ${cfg.githubUser} to ${settings.host}";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.git ];
    environment = {
      GITHUB_USER = cfg.githubUser;
      OWNER_DID = settings.owner;
      KNOT_HOST = settings.host;
      FORKS = builtins.toJSON cfg.forks;
      GIT_TERMINAL_PROMPT = "0";
      EXCLUDE = builtins.toJSON cfg.exclude;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe mirror;
      DynamicUser = true;
      StateDirectory = "tangled-mirror";
      LoadCredential = [
        "app-password:${config.clan.core.vars.generators."tangled-mirror".files.app-password.path}"
      ];
      # The first run clones every repository; later runs are mostly a single
      # 304 from GitHub.
      TimeoutStartSec = "6h";
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };

  # A oneshot's timer never starts a run while the previous one is active.
  systemd.timers.tangled-mirror = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitInactiveSec = cfg.interval;
    };
  };
}
