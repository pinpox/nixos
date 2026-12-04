{
  config,
  pkgs,
  lib,
  ...
}:
with lib;
let
  cfg = config.pinpox.defaults.email;
in
{
  options.pinpox.defaults.email.enable = mkEnableOption "email client config";

  config = mkIf cfg.enable {

    accounts.email.maildirBasePath = "Mail";

    programs.himalaya.enable = true;

    # home-manager's himalaya module still emits the v1 schema, which himalaya
    # 2.0 rejects ("No backend matching `auto` is configured"). Generate the v2
    # layout instead, derived from every account with himalaya enabled.
    xdg.configFile."himalaya/config.toml".source =
      let
        himalayaAccounts = filterAttrs (_: acc: acc.himalaya.enable) config.accounts.email.accounts;
        toHimalaya =
          _: acc:
          let
            sasl.plain = {
              username = acc.userName;
              password.command = acc.passwordCommand;
            };
          in
          {
            default = acc.primary;
            email = acc.address;
            display-name = acc.realName;
            # Folder names differ per server (Stalwart: "Sent Items").
            mailbox.alias = {
              inherit (acc.folders)
                inbox
                sent
                drafts
                trash
                ;
            };
            imap = {
              server = "imaps://${acc.imap.host}:${toString acc.imap.port}";
              inherit sasl;
            };
            smtp = {
              server = "smtps://${acc.smtp.host}:${toString acc.smtp.port}";
              inherit sasl;
            };
          };
      in
      mkForce (
        (pkgs.formats.toml { }).generate "himalaya-config.toml" {
          downloads-dir = "${config.home.homeDirectory}/Downloads";
          # SMTP keeps no copy; append one to each account's `sent` alias.
          message.send.save-copy = "sent";
          accounts = mapAttrs toHimalaya himalayaAccounts;
        }
      );

    programs.aerc = {
      extraConfig.general.unsafe-accounts-conf = true;
      enable = true;
      # stylesets.pinpox = (import ./aerc-style.nix { inherit config;});

      extraConfig = {
        ui = {
          # styleset-name = "pinpox";
          icon-attachment = "a ";
          icon-old = "";
          icon-replied = "↩ ";
        };
        compose.address-book-cmd = "carddav-query %s";

        filters = {
          "text/plain" = "colorize";
          "text/calendar" = "calendar";
          "message/delivery-status" = "colorize";
          "message/rfc822" = "colorize";
          #text/html=pandoc -f html -t plain | colorize
          "text/html" = "! html";
          #text/html=! w3m -T text/html -I UTF-8
          #text/*=bat -fP --file-name="$AERC_FILENAME"
          #application/x-sh=bat -fP -l sh
          #image/*=catimg -w $(tput cols) -
          #subject,~Git(hub|lab)=lolcat -f
          #from,thatguywhodoesnothardwraphismessages=wrap -w 100 | colorize
          ".headers" = "colorize";
          "image/*" = "${pkgs.libsixel}/bin/img2sixel - ";
          # image/*=catimg -w$(tput cols) -
        };
      };
    };

    accounts.email.accounts = {
      # Stalwart on clementine (modules/mail): one mailbox receiving the
      # pablo.tools, pinpox.com and megaclan3000.de catch-alls. The aliases are
      # the addresses the account owns server-side (accounts.pinpox in
      # machines/clementine), the only ones Stalwart lets it send from. The
      # password is an app password created in Bulwark (webmail.pinpox.com).
      pablo_tools = {
        primary = true;
        aerc.enable = true;
        himalaya.enable = true;
        address = "mail@pablo.tools";
        aliases = [
          "git@pablo.tools"
          "github@pablo.tools"
          "pinpox@pablo.tools"
          "mail@pinpox.com"
          "pinpox@pinpox.com"
          "pinpox@megaclan3000.de"
        ];
        realName = "Pablo Ovelleiro Corral";
        maildir.path = "pablo_tools";

        signature = {
          text = ''
            Pablo Ovelleiro Corral

            Web:     https://pablo.tools
            Matrix:  @pinpox:matrix.org
            Github:  https://github.com/pinpox
          '';
          showSignature = "append";
        };

        folders = {
          sent = "Sent Items";
          trash = "Deleted Items";
        };
        userName = "pinpox@pinpox.com";
        passwordCommand = "passage show pinpox.com/himalaya";
        imap = {
          host = "mail.pinpox.com";
          port = 993;
          tls.enable = true;
          authentication = "plain";
        };
        smtp = {
          host = "mail.pinpox.com";
          port = 465;
          authentication = "plain";
        };
      };

      # mailbox.org, kept only for the bare pablo1@mailbox.org address. The
      # custom domains moved to Stalwart, so mailbox.org must not send as them.
      mailbox_org = {
        aerc.enable = true;
        himalaya.enable = true;
        address = "pablo1@mailbox.org";
        realName = "Pablo Ovelleiro Corral";
        maildir.path = "mailbox_org";
        folders.inbox = "INBOX";
        userName = "pablo1@mailbox.org";
        passwordCommand = "passage show mailbox.org/himalaya";
        imap = {
          host = "imap.mailbox.org";
          port = 993;
          tls.enable = true;
          authentication = "plain";
        };
        smtp = {
          host = "smtp.mailbox.org";
          port = 465;
          authentication = "plain";
        };
      };
    };
  };
}
