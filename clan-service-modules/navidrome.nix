{ ... }:
{
  _class = "clan.service";
  manifest.name = "navidrome";
  manifest.description = "Navidrome music streaming server";
  manifest.readme = "Self-hosted music streaming server with subsonic API";
  manifest.categories = [ "Media" ];
  manifest.exports.out = [ "endpoints" ];

  roles.default = {
    description = "Sets up navidrome music server with caddy reverse proxy";
    interface =
      { lib, meta, ... }:
      {
        options = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "music.${meta.domain}";
            description = "Host serving the navidrome instance";
            example = "party.0cx.de";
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
          let
            navidrome = "127.0.0.1:${toString config.services.navidrome.settings.Port}";
          in
          {
            config = {
              # Browser access goes through a Pocket ID login in caddy
              # (caddy-pocketid), which passes the username on to navidrome as
              # Remote-User. The client is the public "navidrome" client in
              # inventory.nix (pocket-id extraClients), with PKCE, so kfbox
              # needs no client secret.
              pinpox.services.caddy-pocketid.enable = true;
              services.caddy = {
                enable = true;
                virtualHosts."${settings.host}".extraConfig = ''
                  # Only caddy-pocketid may set the user header, never the client
                  request_header -Remote-User

                  # Subsonic API (apps sign in with a navidrome API key or
                  # password; the web UI with credentials it got after login)
                  # and public share links stay outside the Pocket ID login
                  @public path /rest/* /share/*
                  handle @public {
                    reverse_proxy ${navidrome}
                  }

                  handle {
                    pocketid_auth {
                      issuer        https://id.pablo.tools
                      client_id     navidrome
                      callback_path /oauth2/callback
                      logout_path   /oauth2/logout
                      refresh
                      forward_claim preferred_username Remote-User
                    }
                    reverse_proxy ${navidrome}
                  }
                '';
              };

              # Mount storagebox
              pinpox.defaults.storagebox = {
                enable = true;
                mountOnAccess = false;
              };

              # Add navidrome user to storage-users group for access to storagebox
              users.users.navidrome.extraGroups = [ "storage-users" ];

              # Set up navidrome
              services.navidrome = {
                enable = true;
                settings.Port = 4533;
                settings.Address = "127.0.0.1";
                settings.MusicFolder = "${config.pinpox.defaults.storagebox.mountPoint}/music";

                # Trust Remote-User from caddy on this host; users that don't
                # exist yet are created on first login
                settings.ExtAuth = {
                  TrustedSources = "127.0.0.1/32";
                  UserHeader = "Remote-User";
                  LogoutURL = "https://${settings.host}/oauth2/logout";
                };

                # Only admins may replace artist images, which every user sees
                settings.EnableArtworkUpload = false;
              };

              # Ensure storagebox is mounted before navidrome starts
              systemd.services.navidrome.unitConfig.RequiresMountsFor = [
                config.pinpox.defaults.storagebox.mountPoint
              ];
            };
          };
      };
  };
}
