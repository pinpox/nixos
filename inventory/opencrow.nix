{ ... }:
{
  # Original bot on matrix.org/porree (kept verbatim; name = container/state dir).
  opencrow-claude = {
    module.input = "self";
    module.name = "@pinpox/opencrow";
    roles.default.machines.porree.settings.environment = {
      # Personal contacts: Stalwart CardDAV (clementine); the work Nextcloud
      # keeps its addressbook. Calendars: every Stalwart calendar over JMAP,
      # through the `jmap` CLI below (needs no config file with these set).
      JMAP_URL = "https://mail.pinpox.com";
      JMAP_USER = "pinpox@pinpox.com";
      STALWART_URL = "https://mail.pinpox.com";
      STALWART_USER = "pinpox@pinpox.com";
      STALWART_ADDRESSBOOK = "default";
      WORK_NEXTCLOUD_URL = "https://nextcloud.clan.lol";
      WORK_NEXTCLOUD_USER = "pinpox";
      OPENCROW_MATRIX_HOMESERVER = "https://matrix.org";
      OPENCROW_MATRIX_USER_ID = "@p.i.m.p.:matrix.org";
      OPENCROW_ALLOWED_USERS = "@pinpox:matrix.org";
      OPENCROW_HEARTBEAT_INTERVAL = "30m";
    };
    roles.default.extraModules = [
      (
        {
          config,
          lib,
          pkgs,
          flake-self,
          pinpox-utils,
          ...
        }:
        let
          instance = config.services.opencrow.instances.claude;
          jmapUnwrapped = flake-self.inputs.skill-collection.packages.${pkgs.stdenv.hostPlatform.system}.jmap;

          # The app password arrives as STALWART_PASSWORD (EnvironmentFile,
          # shared with CardDAV and the mail watcher); jmap reads JMAP_PASSWORD.
          # The container has no keyring, so skip it rather than warn each run.
          jmap = pkgs.writeShellScriptBin "jmap" ''
            JMAP_PASSWORD="$STALWART_PASSWORD" exec ${lib.getExe jmapUnwrapped} --no-keyring "$@"
          '';
        in
        {
          clan.core.vars.generators."opencrow-stalwart" = pinpox-utils.mkEnvGenerator [
            "STALWART_PASSWORD"
          ];
          clan.core.vars.generators."opencrow-nextcloud-work" = pinpox-utils.mkEnvGenerator [
            "WORK_NEXTCLOUD_PASSWORD"
          ];
          clan.core.vars.generators."opencrow-eversports" = pinpox-utils.mkEnvGenerator [
            "EVERSPORTS_EMAIL"
            "EVERSPORTS_PASSWORD"
          ];
          # Integration env files, appended to the bot's token file (lists merge).
          services.opencrow.instances.claude.environmentFiles = [
            config.clan.core.vars.generators."opencrow-stalwart".files.envfile.path
            config.clan.core.vars.generators."opencrow-nextcloud-work".files.envfile.path
            config.clan.core.vars.generators."opencrow-eversports".files.envfile.path
          ];

          # Calendars run through jmap's CLI + its skill. Defining any key of
          # `skills` drops the option default, so `web` is restated here.
          services.opencrow.instances.claude.extraPackages = [ jmap ];
          services.opencrow.instances.claude.skills = {
            web = "${instance.package}/share/opencrow/skills/web";
            jmap = "${jmapUnwrapped}/share/skills/jmap";
          };
        }
      )
    ];
  };

  # Shopping-list bot on traube, next to the kitchen Atom on the home LAN
  # (modules/kitchen-dictation). Its Matrix account is "kitchen" in the
  # matrix instance's users; it logs in with that account's shared password.
  opencrow-kitchen = {
    module.input = "self";
    module.name = "@pinpox/opencrow";
    roles.default.machines.traube.settings = {
      matrixPasswordGenerator = "matrix-user-kitchen";
      environment = {
        OPENCROW_MATRIX_HOMESERVER = "https://matrix.pinpox.com";
        OPENCROW_MATRIX_USER_ID = "@kitchen:pinpox.com";
        OPENCROW_ALLOWED_USERS = "@pinpox:matrix.org,@lislon22:matrix.org";
      };
    };
    roles.default.extraModules = [
      (
        { config, pinpox-utils, ... }:
        {
          # The matrix server declares the same shared generator and
          # creates the account with this password.
          clan.core.vars.generators."matrix-user-kitchen" = pinpox-utils.mkMatrixPassword;

          # Defining any key of `skills` drops the option default, so `web`
          # is restated here.
          services.opencrow.instances.kitchen.skills = {
            web = "${config.services.opencrow.instances.kitchen.package}/share/opencrow/skills/web";
            shopping-list = ../modules/kitchen-dictation/shopping-list;
            kitchen-timer = ../modules/kitchen-dictation/kitchen-timer;
          };

          # The kitchen-dictation bridge on the host runs the timers the bot
          # writes here. Created from inside the container, where the
          # opencrow user exists (see opencrow-claude above).
          containers.opencrow-kitchen.config.systemd.tmpfiles.rules = [
            "d /var/lib/opencrow-kitchen/timers 0750 opencrow opencrow -"
          ];
        }
      )
    ];
  };
}
