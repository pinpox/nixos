{ ... }:
{
  _class = "clan.service";
  manifest.name = "thelounge";
  manifest.description = "The Lounge IRC client and bouncer";
  manifest.readme = "Self-hosted IRC client and bouncer with web interface";
  manifest.categories = [ "Communication" ];
  manifest.exports.out = [ "endpoints" ];

  roles.default = {
    description = "Sets up The Lounge IRC client with caddy reverse proxy";
    interface =
      { lib, meta, ... }:
      {
        options = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "irc.${meta.domain}";
            description = "Host serving the The Lounge instance.";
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
          { config, ... }:
          {
            config = {
              # Browser access goes through a Pocket ID login in caddy
              # (caddy-pocketid), which passes the username on as Remote-User;
              # The Lounge signs that user in without a password (proxyAuthHeader,
              # from the thelounge fork in flake.nix). The client is the
              # public "thelounge" client in inventory.nix (pocket-id
              # extraClients), with PKCE. The Pocket ID username must match the
              # The Lounge user.
              pinpox.services.caddy-pocketid.enable = true;
              services.caddy = {
                enable = true;
                virtualHosts."${settings.host}".extraConfig = ''
                  # Only caddy-pocketid may set the user header, never the client
                  request_header -Remote-User

                  handle {
                    pocketid_auth {
                      issuer        https://id.pablo.tools
                      client_id     thelounge
                      callback_path /oauth2/callback
                      logout_path   /oauth2/logout
                      refresh
                      forward_claim preferred_username Remote-User
                    }
                    reverse_proxy 127.0.0.1:${toString config.services.thelounge.port}
                  }
                '';
              };

              # Set up The Lounge
              services.thelounge = {
                enable = true;
                port = 9090;
                public = false;
                extraConfig = {
                  host = "127.0.0.1";
                  reverseProxy = true;
                  # Sign in the user caddy-pocketid authenticated. Safe because
                  # The Lounge only listens on 127.0.0.1 and caddy removes the
                  # header from what clients send.
                  proxyAuthHeader = "Remote-User";
                  storagePolicy = {
                    enabled = true;
                    maxAgeDays = 365;
                    deletionPolicy = "everything";
                  };
                  theme = "morning";
                  # The startup update check crashes thelounge (got retry bug)
                  # while the history load blocks the event loop. Needs the
                  # patched package from overlays/default.nix.
                  disableUpdateCheck = true;
                  # Messages per channel kept in memory and loaded from the
                  # sqlite logs on startup (default 10000). Halved to cut
                  # startup time and RAM; older history stays searchable.
                  maxHistory = 5000;
                };
              };

              # Backup paths
              pinpox.services.restic-client.backup-paths-offsite = [
                "/var/lib/thelounge/certificates"
                "/var/lib/thelounge/config.js"
                # Don't backup logs for now - too big.
                # "/var/lib/thelounge/logs"
                # "/var/lib/thelounge/packages"
                "/var/lib/thelounge/sts-policies.json"
                "/var/lib/thelounge/users"
                "/var/lib/thelounge/vapid.json"
              ];
            };
          };
      };
  };
}
