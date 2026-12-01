{ settings }:
{
  lib,
  pkgs,
  ...
}:
let
  index = pkgs.writers.writePython3Bin "tangled-index" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./index.py);
in
{
  # Static user (not DynamicUser) so the state directory can be world
  # readable and Caddy can serve repos.json from it.
  users.users.tangled-index = {
    isSystemUser = true;
    group = "tangled-index";
  };
  users.groups.tangled-index = { };

  systemd.services.tangled-index = {
    description = "Index the repositories on ${settings.host} for its homepage";
    after = [ "knot-rs.service" ];
    environment.KNOT_URL = "http://127.0.0.1:${toString settings.port}";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe index;
      User = "tangled-index";
      Group = "tangled-index";
      StateDirectory = "tangled-index";
      StateDirectoryMode = "0755";
    };
  };

  # Each run is one listRepos request unless a repo changed.
  systemd.timers.tangled-index = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitInactiveSec = "1min";
    };
  };

  services.caddy.virtualHosts."${settings.host}".extraConfig = lib.mkBefore ''
    handle /repos.json {
      root * /var/lib/tangled-index
      header Cache-Control "no-cache"
      file_server
    }
  '';
}
