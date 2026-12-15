{ ... }:
{
  _class = "clan.service";
  manifest.name = "garmin-mcp";
  manifest.description = "Garmin Connect MCP server (official Personal API)";
  manifest.readme = ''
    Read-only MCP server for Garmin Connect health and activity data, built on
    Garmin's official Personal API (garmin-personal-mcp). Served over
    streamable HTTP at https://<host>/mcp behind caddy (caddy-pocketid's
    pocketid_bearer), which only forwards requests carrying a Pocket ID access
    token for the resource https://<host>/mcp, issued to Claude's client
    (Client ID Metadata Document), for one of `allowedSubjects`.

    Claude finds Pocket ID through the protected resource metadata at
    https://<host>/.well-known/oauth-protected-resource/mcp. In claude.ai, add
    the connector with the URL https://<host>/mcp and OAuth sign-in through
    Claude's OAuth client (CIMD).

    Pocket ID needs, besides Claude's CIMD URL in CIMD_URL_ALLOWLIST, an API
    with the resource URI https://<host>/mcp that metadata document clients
    may use (Administration > APIs > Metadata documents). That is set up in
    the Pocket ID UI or API; the clan pocket-id service doesn't manage APIs.

    Vars on the machine:
    - garmin-mcp-api-key/api-key: Personal API key, prompted. Create it at
      https://connect.garmin.com/app/settings/personalApiToken. It expires
      after at most a year; rotate with
      `clan vars generate <machine> --generator garmin-mcp-api-key --regenerate`,
      deploy, then restart garmin-mcp.service (the secret path does not
      change, so the unit is not restarted on its own).
  '';
  manifest.categories = [ "Health" ];
  manifest.exports.out = [ "endpoints" ];

  roles.default = {
    description = "Runs garmin-personal-mcp behind caddy with Pocket ID bearer-token auth";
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

          allowedSubjects = lib.mkOption {
            type = lib.types.nonEmptyListOf lib.types.str;
            description = ''
              Pocket ID user IDs (the `sub` claim) allowed to use the server.
              The Garmin data is one person's, while any Pocket ID user can
              get a token for Claude's client, so the token alone isn't enough.
            '';
            example = [ "23794605-ed3f-469e-81e8-8f92cb4f5b92" ];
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
            lib,
            pkgs,
            ...
          }:
          let
            apiKey = config.clan.core.vars.generators."garmin-mcp-api-key".files."api-key".path;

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

            pinpox.services.caddy-pocketid.enable = true;
            services.caddy = {
              enable = true;
              virtualHosts."${settings.host}".extraConfig = ''
                # pocketid_bearer only passes requests with a valid token on,
                # replacing any X-Pocket-ID-Subject the client sent with the
                # token's sub. (No request_header here: caddy orders it after
                # pocketid_bearer, so it would delete the forwarded subject.)
                pocketid_bearer {
                  issuer        https://id.pablo.tools
                  resource      https://${settings.host}/mcp
                  client_id     https://claude.ai/oauth/mcp-oauth-client-metadata
                  forward_claim sub X-Pocket-ID-Subject
                }

                @allowed header X-Pocket-ID-Subject ${lib.concatStringsSep " " settings.allowedSubjects}
                handle @allowed {
                  reverse_proxy 127.0.0.1:${toString settings.port}
                }
                handle {
                  respond 403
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
