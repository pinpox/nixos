{ ... }:
{
  _class = "clan.service";
  manifest.name = "garmin-mcp";
  manifest.description = "Garmin Connect MCP server (official Personal API)";
  manifest.readme = ''
    Read-only MCP server for Garmin Connect health and activity data, built on
    Garmin's official Personal API (garmin-personal-mcp). Served over
    streamable HTTP at https://<host>/mcp behind caddy, which only forwards
    requests carrying `Authorization: Bearer <token>`.

    Vars on the machine:
    - garmin-mcp-api-key/api-key: Personal API key, prompted. Create it at
      https://connect.garmin.com/app/settings/personalApiToken. It expires
      after at most a year; rotate with
      `clan vars generate <machine> --generator garmin-mcp-api-key --regenerate`,
      deploy, then restart garmin-mcp.service (the secret path does not
      change, so the unit is not restarted on its own).
    - garmin-mcp-bearer/token: generated client token, read it with
      `clan vars get <machine> garmin-mcp-bearer/token` and configure it in
      the MCP client (claude.ai: API key, sent as Authorization: Bearer).
  '';
  manifest.categories = [ "Health" ];
  manifest.exports.out = [ "endpoints" ];

  roles.default = {
    description = "Runs garmin-personal-mcp behind caddy with bearer-token auth";
    interface =
      { lib, meta, ... }:
      {
        options = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "garmin.${meta.domain}";
            description = "Host serving the MCP endpoint (path /mcp)";
            example = "garmin.example.com";
          };

          port = lib.mkOption {
            type = lib.types.port;
            default = 8491;
            description = "Local port garmin-personal-mcp listens on (127.0.0.1 only)";
          };
        };
      };

    perInstance =
      {
        settings,
        mkExports,
        ...
      }:
      {
        exports = mkExports { endpoints.hosts = [ settings.host ]; };

        nixosModule =
          {
            config,
            pkgs,
            ...
          }:
          let
            apiKey = config.clan.core.vars.generators."garmin-mcp-api-key".files."api-key".path;
            caddyMatcher = config.clan.core.vars.generators."garmin-mcp-bearer".files."caddy-matcher".path;

            # The Garmin client reads the key from GARMIN_PERSONAL_API_KEY;
            # take it from the systemd credential instead of a world-readable
            # unit environment.
            start = pkgs.writeShellScript "garmin-mcp-start" ''
              GARMIN_PERSONAL_API_KEY="$(< "$CREDENTIALS_DIRECTORY/api-key")"
              export GARMIN_PERSONAL_API_KEY
              exec ${pkgs.lib.getExe pkgs.garmin-personal-mcp} --http \
                --host 127.0.0.1 --port ${toString settings.port} \
                --allowed-host ${settings.host}
            '';
          in
          {
            clan.core.vars.generators."garmin-mcp-api-key" = {
              files."api-key" = { };
              prompts.api-key = {
                type = "hidden";
                description = "Garmin Connect Personal API key (connect.garmin.com/app/settings/personalApiToken)";
              };
              runtimeInputs = [ pkgs.coreutils ];
              script = ''
                tr -d '[:space:]' < "$prompts/api-key" > "$out/api-key"
              '';
            };

            # Clients authenticate to caddy with a static bearer token. caddy
            # imports a matcher snippet holding it (same pattern as the
            # basic_auth imports on porree).
            clan.core.vars.generators."garmin-mcp-bearer" = {
              files."token" = { };
              files."caddy-matcher" = {
                owner = "caddy";
                group = "caddy";
              };
              runtimeInputs = [
                pkgs.coreutils
                pkgs.openssl
              ];
              script = ''
                openssl rand -hex 32 | tr -d '\n' > "$out/token"
                printf '@garmin_mcp_authorized header Authorization "Bearer %s"\n' \
                  "$(cat "$out/token")" > "$out/caddy-matcher"
              '';
            };

            services.caddy = {
              enable = true;
              virtualHosts."${settings.host}".extraConfig = ''
                import ${caddyMatcher}
                handle @garmin_mcp_authorized {
                  reverse_proxy 127.0.0.1:${toString settings.port}
                }
                handle {
                  respond 401
                }
              '';
            };

            systemd.services.garmin-mcp = {
              description = "Garmin Connect MCP server (Personal API)";
              wantedBy = [ "multi-user.target" ];
              wants = [ "network-online.target" ];
              after = [ "network-online.target" ];

              # HOME holds the bearer-token cache the Garmin client writes to
              # ~/.config/garmin/.
              environment = {
                HOME = "/var/lib/garmin-mcp";
                GARMIN_MCP_DOWNLOAD_DIR = "/var/lib/garmin-mcp/downloads";
              };

              serviceConfig = {
                ExecStart = start;
                LoadCredential = [ "api-key:${apiKey}" ];
                Restart = "on-failure";
                RestartSec = 5;

                DynamicUser = true;
                StateDirectory = "garmin-mcp";
                StateDirectoryMode = "0700";
                UMask = "0077";

                CapabilityBoundingSet = "";
                LockPersonality = true;
                NoNewPrivileges = true;
                PrivateDevices = true;
                ProtectClock = true;
                ProtectControlGroups = true;
                ProtectHome = true;
                ProtectHostname = true;
                ProtectKernelLogs = true;
                ProtectKernelModules = true;
                ProtectKernelTunables = true;
                ProtectProc = "invisible";
                RestrictAddressFamilies = [
                  "AF_INET"
                  "AF_INET6"
                  "AF_UNIX"
                ];
                RestrictNamespaces = true;
                RestrictRealtime = true;
                SystemCallArchitectures = "native";
                SystemCallFilter = [ "@system-service" ];
              };
            };
          };
      };
  };
}
