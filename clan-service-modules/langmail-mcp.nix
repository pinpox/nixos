{ ... }:
{
  _class = "clan.service";
  manifest.name = "langmail-mcp";
  manifest.description = "Langmail MCP server for a Stalwart mailbox, never sends";
  manifest.readme = ''
    MCP server for the mail, calendar, contacts and files of one Stalwart
    account (langmail-mcp, self-hosted mode). Served over streamable HTTP at
    https://<host>/mcp behind caddy, which only forwards /mcp requests carrying
    `Authorization: Bearer <token>`; langmail-mcp checks the same token again.
    /attachments/ and /image-proxy/ are passed through without it: those are
    the one-off links download_attachment, upload_attachments and
    preview_email mint, and the unguessable token in each link is the
    credential.

    Sending is ruled out twice:
    - langmail-mcp runs with `--access no-send` (or `read-only`; `everything`
      is not accepted by this module). Tools that reach other people
      (send_draft, reply_to_message, forward_message, unsubscribe_from_list,
      respond_to_event, share_calendar) are not offered, events are written
      without attendees, and mail rules cannot forward. Replies are staged
      with create_draft and wait in Drafts for you.
    - The Stalwart app password itself should not be able to send, so a bug
      in langmail-mcp cannot either. Create it for your own account in the
      Stalwart web UI (Account > Credentials > App Passwords) with
      permissions mode "Disable" and these permissions:
        emailSend, jmapEmailSubmissionCreate, jmapEmailSubmissionUpdate,
        calendarSchedulingSend, jmapSieveScriptCreate, jmapSieveScriptUpdate
      (the sieve ones keep a forwarding rule from being written; the mail-rule
      tools then fail). Restrict it to the serving machine's IP as well.

    Vars on the machine:
    - langmail-mcp-stalwart/password: that app password, prompted.
      Rotate with
      `clan vars generate <machine> --generator langmail-mcp-stalwart --regenerate`,
      deploy, then restart langmail-mcp.service.
    - langmail-mcp-bearer/token: generated client token, read it with
      `clan vars get <machine> langmail-mcp-bearer/token` and configure it in
      the MCP client (claude.ai: API key, sent as Authorization: Bearer).
  '';
  manifest.categories = [ "Email" ];
  manifest.exports.out = [ "endpoints" ];

  roles.default = {
    description = "Runs langmail-mcp (no-send) behind caddy with bearer-token auth";
    interface =
      { lib, meta, ... }:
      {
        options = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "langmail.${meta.domain}";
            description = "Host serving the MCP endpoint (path /mcp)";
            example = "langmail.example.com";
          };

          port = lib.mkOption {
            type = lib.types.port;
            default = 8492;
            description = "Local port langmail-mcp listens on (127.0.0.1 only)";
          };

          stalwartUrl = lib.mkOption {
            type = lib.types.str;
            description = "Stalwart base URL; JMAP and CalDAV are reached under it";
            example = "https://mail.example.com";
          };

          username = lib.mkOption {
            type = lib.types.str;
            description = "Stalwart account the app password belongs to";
            example = "alice@example.com";
          };

          email = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Address drafts are written from. Needed only when the login is
              not an email address and the account has several identities.
            '';
          };

          # "everything" is left out on purpose: it would let the agent send.
          access = lib.mkOption {
            type = lib.types.enum [
              "no-send"
              "read-only"
            ];
            default = "no-send";
            description = "langmail-mcp access level; no-send stages drafts but never sends";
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
            password = config.clan.core.vars.generators."langmail-mcp-stalwart".files."password".path;
            bearer = config.clan.core.vars.generators."langmail-mcp-bearer".files;

            # Both secrets are read from environment variables only (a flag
            # would show in the process list); take them from systemd
            # credentials instead of a world-readable unit environment.
            start = pkgs.writeShellScript "langmail-mcp-start" ''
              STALWART_PASSWORD="$(< "$CREDENTIALS_DIRECTORY/stalwart-password")"
              MCP_AUTH_TOKEN="$(< "$CREDENTIALS_DIRECTORY/bearer-token")"
              export STALWART_PASSWORD MCP_AUTH_TOKEN
              exec ${lib.getExe pkgs.langmail-mcp} \
                --transport http \
                --host 127.0.0.1 --port ${toString settings.port} \
                --public-url https://${settings.host} \
                --access ${settings.access} \
                --stalwart-url ${lib.escapeShellArg settings.stalwartUrl} \
                --username ${lib.escapeShellArg settings.username} ${
                  lib.optionalString (settings.email != null) "--email ${lib.escapeShellArg settings.email}"
                }
            '';
          in
          {
            clan.core.vars.generators."langmail-mcp-stalwart" = {
              files."password" = { };
              prompts.password = {
                type = "hidden";
                description = "Stalwart app password for ${settings.username} (permissions: Disable emailSend etc., see the langmail-mcp module readme)";
              };
              runtimeInputs = [ pkgs.coreutils ];
              script = ''
                tr -d '[:space:]' < "$prompts/password" > "$out/password"
              '';
            };

            # Clients authenticate with a static bearer token, checked by caddy
            # (matcher snippet, same pattern as garmin-mcp) and by langmail-mcp.
            clan.core.vars.generators."langmail-mcp-bearer" = {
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
                printf '@langmail_mcp_authorized header Authorization "Bearer %s"\n' \
                  "$(cat "$out/token")" > "$out/caddy-matcher"
              '';
            };

            services.caddy = {
              enable = true;
              virtualHosts."${settings.host}".extraConfig = ''
                import ${bearer."caddy-matcher".path}
                @langmail_mcp_links path /attachments/* /image-proxy/*
                handle @langmail_mcp_links {
                  reverse_proxy 127.0.0.1:${toString settings.port}
                }
                handle @langmail_mcp_authorized {
                  reverse_proxy 127.0.0.1:${toString settings.port}
                }
                handle {
                  respond 401
                }
              '';
            };

            systemd.services.langmail-mcp = {
              description = "Langmail MCP server (${settings.access})";
              wantedBy = [ "multi-user.target" ];
              wants = [ "network-online.target" ];
              after = [ "network-online.target" ];

              serviceConfig = {
                ExecStart = start;
                LoadCredential = [
                  "stalwart-password:${password}"
                  "bearer-token:${bearer."token".path}"
                ];
                Restart = "on-failure";
                RestartSec = 5;

                DynamicUser = true;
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
