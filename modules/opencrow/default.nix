{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
# Porree-side OpenCrow mail glue: the starred-mail watcher (goimapnotify +
# himalaya) that feeds the "claude" bot via its trigger pipe. The bot instances
# and their secrets live in the @pinpox/opencrow clan service; this module is
# the remaining mail integration, to be refactored/folded in later.
let
  cfg = config.pinpox.services.opencrow;

  # State dir of the "claude" opencrow instance (clan service instance name
  # "claude" → /var/lib/opencrow-claude). The mail watcher writes fetched mail
  # and trigger lines into this instance's state, which the clan service
  # bind-mounts into that bot's container.
  stateDir = "/var/lib/opencrow-claude";

  # The mailbox on Stalwart (modules/mail), read with the app password the
  # claude bot already uses for CalDAV/CardDAV (STALWART_PASSWORD, generator
  # in inventory/opencrow.nix).
  imapHost = "mail.pinpox.com";
  imapUser = "pinpox@pinpox.com";
  credentials = config.clan.core.vars.generators."opencrow-stalwart".files."envfile".path;

  # Himalaya 2.x config for the mail fetcher (IMAP only, no SMTP)
  himalayaFetcherConfig = (pkgs.formats.toml { }).generate "himalaya-fetcher-config.toml" {
    accounts.stalwart = {
      default = true;
      email = imapUser;
      imap = {
        server = "imaps://${imapHost}:993";
        sasl.plain = {
          username = imapUser;
          password.command = [
            "printenv"
            "STALWART_PASSWORD"
          ];
        };
      };
    };
  };

  # Script that fetches starred/flagged emails to a directory
  # NOTE: goimapnotify does not pass its environment to child scripts,
  # so we source the envfile explicitly to get STALWART_PASSWORD.
  onChangedMailScript = pkgs.writeShellScript "opencrow-fetch-starred" ''
    set -euo pipefail

    set -a
    source ${credentials}
    set +a

    himalaya() { ${lib.getExe pkgs.himalaya} -c ${himalayaFetcherConfig} "$@"; }

    MAIL_DIR="${stateDir}/mail-inbox"
    PIPE="${stateDir}/sessions/trigger.pipe"
    mkdir -p "$MAIL_DIR"

    # List flagged messages, get their IDs
    ids=$(himalaya --json envelope search --mailbox INBOX flag flagged \
      | ${lib.getExe pkgs.jq} -r '.envelopes[].id')
    [ -z "$ids" ] && exit 0

    for id in $ids; do
      himalaya message read --mailbox INBOX "$id" > "$MAIL_DIR/$(date +%s)-''${id}.txt"
      himalaya flag remove --mailbox INBOX --flag flagged "$id"
      himalaya message move --from INBOX --to Archive "$id"
    done

    # Notify the bot
    [ -p "$PIPE" ] && echo "New starred emails arrived. Read them from $MAIL_DIR" > "$PIPE"
  '';

  # goimapnotify configuration
  goimapnotifyConfig = pkgs.writeText "goimapnotify-config.yaml" (
    builtins.toJSON {
      configurations = [
        {
          host = imapHost;
          port = 993;
          tls = true;
          tlsOptions = {
            rejectUnauthorized = true;
          };
          username = imapUser;
          passwordCMD = "${lib.getExe' pkgs.coreutils "printenv"} STALWART_PASSWORD";
          boxes = [
            {
              mailbox = "INBOX";
              onChangedMail = toString onChangedMailScript;
            }
          ];
        }
      ];
    }
  );
in
{

  options.pinpox.services.opencrow.enable =
    mkEnableOption "opencrow starred-mail watcher (bot instances + their secrets are the @pinpox/opencrow clan service)";

  config = mkIf cfg.enable {

    # Mail inbox directory the watcher writes into. Lives inside the "claude"
    # instance's state dir (created world-writable so the host watcher writes
    # and the container's opencrow user reads).
    systemd.tmpfiles.rules = [
      "d ${stateDir}/mail-inbox 0777 root root -"
    ];

    # goimapnotify service: watches for starred emails and fetches them
    systemd.services.opencrow-goimapnotify = {
      description = "Watch IMAP for starred emails and fetch them for opencrow";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = with pkgs; [
        coreutils
        bash
        himalaya
        jq
      ];
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.goimapnotify} -conf ${goimapnotifyConfig}";
        EnvironmentFile = credentials;
        Restart = "on-failure";
        RestartSec = "10s";
      };
    };
  };
}
