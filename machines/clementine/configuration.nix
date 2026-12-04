{
  config,
  mc3000,
  trippy-track,
  pinpox-utils,
  ...
}:
{
  imports = [ trippy-track.nixosModules.default ];

  clan.core.networking.targetHost = "152.53.139.179";
  # Build on machine executing the clan; 4 GiB without swap OOMs on Rust builds
  # (knot-server).
  clan.core.networking.buildHost = "pinpox@localhost";
  networking.hostName = "clementine";

  networking.interfaces.ens3 = {
    ipv6.addresses = [
      {
        address = "2a0a:4cc0:c0:f339::1";
        prefixLength = 64;
      }
    ];
  };

  pinpox.services.twitch-first.enable = true;

  # Mail: Stalwart 0.16 + Bulwark webmail (migrated from kfbox). pinpox.com is
  # the primary domain (mail host mail.pinpox.com, webmail webmail.pinpox.com,
  # mailbox pinpox@pinpox.com); pablo.tools (moved from mailbox.org) and
  # megaclan3000.de are secondary domains. All catch-all into the one pinpox
  # mailbox, who owns pinpox@ in each domain plus the extraAddresses (send-as).
  # lislon later. The module opens its own mail ports (25/465/993) and adds
  # the Caddy vhosts.
  pinpox.services.mail = {
    enable = true;
    primaryDomain = "pinpox.com";
    domains = {
      "pinpox.com".catchAll = "pinpox@pinpox.com";
      "pablo.tools".catchAll = "pinpox@pablo.tools";
      "megaclan3000.de".catchAll = "pinpox@megaclan3000.de";
    };
    accounts.pinpox = {
      domain = "pinpox.com";
      aliasDomains = [
        "pablo.tools"
        "megaclan3000.de"
      ];
      extraAddresses = [
        "mail@pinpox.com"
        "mail@pablo.tools"
        "git@pablo.tools"
        "github@pablo.tools"
      ];
    };
  };

  # Parley: federated chat over IRC. Identities are nick@pinpox.com, served
  # from chat.pinpox.com (web + IRC over TLS on 6697). Login is OIDC only via
  # Pocket ID; IRC clients use tokens from https://chat.pinpox.com/settings.
  # Needs DNS:
  #   chat.pinpox.com A/AAAA -> this host
  #   _parley._tcp.pinpox.com SRV 0 0 443 chat.pinpox.com.
  pinpox.services.parley = {
    # enable = true;
    enable = false;
    domain = "pinpox.com";
    host = "chat.pinpox.com";
  };

  clan.core.vars.generators."trippy-track" = pinpox-utils.mkEnvGenerator [
    "OIDC_ISSUER_URL"
    "OIDC_CLIENT_ID"
    "OIDC_CLIENT_SECRET"
    "OIDC_REDIRECT_URL"

    "VAPID_PRIVATE_KEY"
    "VAPID_PUBLIC_KEY"
    "VAPID_CONTACT"
  ];

  services.trippy-track = {
    enable = true;
    port = 8090;
    environmentFile = config.clan.core.vars.generators."trippy-track".files."envfile".path;
  };

  services.qemuGuest.enable = true;

  networking.firewall = {
    enable = true;
    allowPing = true;
    allowedTCPPorts = [
      80
      443
      22
    ];
  };

  services.caddy = {
    enable = true;
    virtualHosts = {
      "megaclan3000.de".extraConfig = ''
        handle /.well-known/caldav {
          redir https://mail.pinpox.com/dav/cal 301
        }
        handle /.well-known/carddav {
          redir https://mail.pinpox.com/dav/card 301
        }
        handle /.well-known/autoconfig/* {
          redir https://autoconfig.megaclan3000.de{uri} 301
        }

        handle {
          root * ${mc3000.packages.x86_64-linux.mc3000}
          file_server
          encode zstd gzip
        }
      '';
      "travel.pinpox.com".extraConfig = ''
        reverse_proxy localhost:8090
      '';
    };
  };
}
