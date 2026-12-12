{
  config,
  pkgs,
  lib,
  ...
}:
with lib;
let
  cfg = config.pinpox.services.mail;

  # Shared identity/hosts for the whole stack (Stalwart server + Bulwark webmail).
  # The mail host follows the primary domain (mail.<primaryDomain> / webmail.<...>),
  # so primaryDomain is the single knob that re-homes the whole stack.
  fqdn = "mail.${cfg.primaryDomain}"; # mail server hostname (cert CN / what clients connect to)
  webmailHost = "webmail.${cfg.primaryDomain}"; # Bulwark webmail vhost
  jmapUrl = "https://${fqdn}"; # Bulwark -> Stalwart JMAP endpoint
  issuerUrl = "https://id.pablo.tools"; # Pocket ID, shared OIDC issuer for server + webmail
  oidcClientId = "bulwark"; # Pocket ID public (PKCE) client id
  # Pocket ID public client of Stalwart's own WebUI (/admin, /account). 1.x has
  # no built-in client id, so the WebUI Application is pointed at this one.
  webuiClientId = "stalwart-webui";

  certDir = "/var/lib/acme/${fqdn}";
  dataDir = "/var/lib/stalwart";
  # Stopped-server copy of the store, written before each restic run.
  snapshotDir = "/var/backup/stalwart/store";

  pkg = pkgs.stalwart_1_1;
  cli = pkgs.stalwart-cli;

  # Stalwart resolves through the local unbound (clan dm-dns), which recurses
  # itself instead of forwarding to systemd-resolved and so the provider's shared
  # resolvers: Spamhaus and dnswl refuse DNSBL lookups from those, and Stalwart
  # only enables DANE with a DNSSEC-validating resolver.
  unbound = config.services.unbound;

  # Port 80 vhost: answer the ACME HTTP-01 challenge for the mail-port cert
  # (lego) and redirect everything else to HTTPS.
  mailHttpConfig = ''
    handle /.well-known/acme-challenge/* {
      root * /var/lib/acme/acme-challenge
      file_server
    }
    handle {
      redir https://{host}{uri} permanent
    }
  '';

  # Mail-client autodiscovery vhosts. Stalwart already serves Mozilla autoconfig
  # (/mail/config-v1.1.xml and /.well-known/autoconfig/mail/config-v1.1.xml) plus
  # Microsoft Autodiscover (POST /autodiscover/autodiscover.xml) on its HTTP
  # listener - but clients probe autoconfig.<domain> / autodiscover.<domain>, so
  # without these vhosts they only ever get a TLS error. Caddy auto-issues the
  # certs (needs matching A/AAAA records per hosted domain).
  discoveryProxy = ''
    encode zstd gzip
    reverse_proxy 127.0.0.1:8080
  '';

  # Stalwart 1.x keeps ONLY the data-store definition in its config file
  # (`--config`); everything else (listeners, TLS, directories, admin) lives in
  # the registry DB and is driven declaratively with `stalwart-cli apply` (see
  # the reconcile service). RocksDbStore has serde defaults for the rest.
  configFile = pkgs.writeText "stalwart-config.json" (
    builtins.toJSON {
      "@type" = "RocksDb";
      path = "${dataDir}/store";
    }
  );

  # localId for a Domain's in-plan #reference (SystemSettings.defaultDomainId).
  # Upserts match on `name`, so this label only scopes the cross-reference.
  domId = name: "dom_" + replaceStrings [ "." "-" ] [ "_" "_" ] name;

  domainOp =
    name:
    let
      d = cfg.domains.${name};
    in
    {
      "@type" = "upsert";
      object = "Domain";
      matchOn = [ "name" ];
      value.${domId name} = {
        inherit name;
        enable = true;
        # Static DKIM keys. The default is Automatic management, which rotates
        # every 90 days using date-based selectors (v1-rsa-<date>) - each
        # rotation would silently invalidate the DKIM TXT records published in
        # DNS and break outbound signing. Manual keeps the current keypair
        # (RSA + Ed25519) forever, so the DNS records stay valid. Manual never
        # creates keys, so the reconciler generates them once for any domain
        # that has none.
        dkimManagement."@type" = "Manual";
      }
      // optionalAttrs (d.catchAll != null) { catchAllAddress = d.catchAll; }
      // optionalAttrs (d.aliases != [ ]) { aliases = d.aliases; };
    };

  # value-map key for an Account op (accounts aren't cross-referenced, so this
  # only needs to be unique + a valid attr name).
  acctId = name: "acct_" + replaceStrings [ "." "-" ] [ "_" "_" ] name;

  # Pre-create the OIDC user as a local principal that OWNS addresses in other
  # domains (send-as). Matched by name + domain, which hits the OIDC-provisioned
  # account (no duplicate); emailAddress is server-set (derived from both), so
  # it cannot be sent. Alias sync is additive on re-login, so this only adds
  # the alias addresses: <name>@<each aliasDomain> plus every extraAddress.
  # Owning an address is what lets the account send from it (SMTP
  # mustMatchSender, JMAP Identity/set); a catch-all only routes inbound mail.
  # Only emitted when the account declares any alias.
  accountOp =
    name:
    let
      a = cfg.accounts.${name};
      owned =
        map (d: {
          local = name;
          domain = d;
        }) a.aliasDomains
        ++ map (addr: {
          local = head (splitString "@" addr);
          domain = last (splitString "@" addr);
        }) a.extraAddresses;
    in
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [
        "name"
        "domainId"
      ];
      value.${acctId name} = {
        "@type" = "User";
        inherit name;
        domainId = "#${domId a.domain}";
        roles."@type" = "User";
        aliases = listToAttrs (
          imap0 (i: o: {
            name = toString i;
            value = {
              enable = true;
              name = o.local;
              domainId = "#${domId o.domain}";
            };
          }) owned
        );
      };
    };

  # Recipients refused at SMTP RCPT time (550), from every domain's `blocked`.
  # The RCPT-stage script runs before alias/catch-all resolution, so it still
  # sees the address the sender used and the sender gets the bounce, not us.
  blockedAddresses = concatLists (mapAttrsToList (d: v: map (l: "${l}@${d}") v.blocked) cfg.domains);
  blocklistName = "rcpt-blocklist";
  blocklistOps = [
    # Always upserted, deactivated when the list is empty, so removing the
    # last entry converges instead of leaving a stale script behind.
    {
      "@type" = "upsert";
      object = "SieveSystemScript";
      matchOn = [ "name" ];
      value.blocklist = {
        name = blocklistName;
        description = "Reject blocked recipients (pinpox.services.mail.domains.<d>.blocked)";
        isActive = blockedAddresses != [ ];
        contents =
          if blockedAddresses == [ ] then
            "keep;\n"
          else
            ''
              require ["envelope", "reject"];
              if envelope :is "to" [${concatMapStringsSep ", " (a: ''"${a}"'') blockedAddresses}] {
                reject "550 5.1.1 Recipient address rejected";
              }
            '';
      };
    }
    {
      "@type" = "update";
      object = "MtaStageRcpt";
      value.script."else" = if blockedAddresses == [ ] then "false" else "'${blocklistName}'";
    }
  ];

  # SMTP send-as for catch-alls. An account may use any sender address in a
  # domain whose catch-all it owns (its own address, <name>@<aliasDomain> or an
  # extraAddress), alias domains included. 1.x aliases are single addresses, so
  # owning the catch-all does not do this by itself: mustMatchSender answers
  # `501 5.5.4 You are not allowed to send from this address.` Every other
  # sender keeps the default check (`else = true`). authenticated_as is the
  # login, the account's full address.
  ownedAddresses =
    name: a: [ "${name}@${a.domain}" ] ++ map (d: "${name}@${d}") a.aliasDomains ++ a.extraAddresses;
  catchAllDomains =
    name: a:
    concatLists (
      mapAttrsToList (
        d: v: optionals (elem v.catchAll (ownedAddresses name a)) ([ d ] ++ v.aliases)
      ) cfg.domains
    );
  sendAsRules = filter (r: r.domains != [ ]) (
    mapAttrsToList (name: a: {
      login = "${name}@${a.domain}";
      domains = catchAllDomains name a;
    }) cfg.accounts
  );
  # Always written, so dropping the last rule converges back to the default.
  sendAsOp = {
    "@type" = "update";
    object = "MtaStageAuth";
    value.mustMatchSender = {
      match = listToAttrs (
        imap0 (i: r: {
          name = toString i;
          value = {
            "if" =
              "authenticated_as == '${r.login}' && ("
              + concatMapStringsSep " || " (d: "sender_domain == '${d}'") r.domains
              + ")";
            "then" = "false";
          };
        }) sendAsRules
      );
      "else" = "true";
    };
  };

  # Declarative registry config, applied with `stalwart-cli apply` (NDJSON, one
  # op per line). Idempotent: singletons use `update`, others `upsert` matched
  # on a stable scalar; `#localId` strings are cross-op references the server
  # resolves. NOTE: never set `proxyTrustedNetworks` here - in Stalwart that
  # enables the PROXY protocol (not X-Forwarded-For), which breaks Caddy's
  # plain-HTTP reverse proxy (empty replies).
  planLines = [
    # OIDC directory -> Pocket ID. `usernameDomain` (= primaryDomain) makes the
    # mailbox address <preferred_username>@<primaryDomain>, decoupled from the
    # IdP's email claim. Pocket ID's JWT access tokens carry the client id as
    # `aud`, so only tokens issued to Bulwark and the WebUI are accepted. They
    # carry none of the Stalwart/interoperable scopes, so `unscopedTokens =
    # full` gives them the account's full permissions as 0.16 did (Bulwark's
    # app-password page needs more than mail access); that is only safe with
    # this strict audience list. Opaque tokens stay rejected (default).
    {
      "@type" = "upsert";
      object = "Directory";
      matchOn = [ "description" ];
      value.pocketid = {
        "@type" = "Oidc";
        description = "pocket-id";
        inherit issuerUrl;
        acceptedAudiences = {
          ${oidcClientId} = true;
          ${webuiClientId} = true;
        };
        unscopedTokens = "full";
        claimUsername = "preferred_username";
        usernameDomain = cfg.primaryDomain;
        claimName = "name";
        claimGroups = "groups";
      };
    }
  ]
  # One Domain per hosted domain (must exist before accounts / SystemSettings
  # reference it), each with its optional catch-all + alias domains.
  ++ map domainOp (attrNames cfg.domains)
  # Pre-created principals with owned addresses in other domains (send-as),
  # after the Domains they reference. Only accounts that declare any alias.
  ++ map accountOp (
    attrNames (filterAttrs (_: a: a.aliasDomains != [ ] || a.extraAddresses != [ ]) cfg.accounts)
  )
  # RCPT-stage recipient blocklist (system Sieve script + its stage hook).
  ++ blocklistOps
  ++ [ sendAsOp ]
  ++ [
    # Delegate authentication to the OIDC directory.
    {
      "@type" = "update";
      object = "Authentication";
      value.directoryId = "#pocketid";
    }
    # HTTP server: allow the webmail's cross-origin JMAP calls
    # (usePermissiveCors) and take the real client IP from the X-Forwarded-For
    # header set by Caddy, the one proxy in front. This is the CORRECT
    # forwarded-IP knob - NOT proxyTrustedNetworks (PROXY protocol). Needs a
    # settings reload (see the reconcile ReloadSettings step).
    {
      "@type" = "update";
      object = "Http";
      value = {
        usePermissiveCors = true;
        clientIpSource = "xForwardedFor";
        forwardedHops = 1;
      };
    }
    # Expire authentication-failure bans after an hour
    {
      "@type" = "update";
      object = "Security";
      value.authBanPeriod = 3600000;
    }
    {
      "@type" = "update";
      object = "DnsResolver";
      value = {
        "@type" = "Custom";
        # Registry lists are objects keyed by index. Stalwart only trusts DNSSEC
        # (and so enables DANE) with a non-UDP connection; unbound validates.
        servers = genAttrs [ "0" "1" ] (i: {
          protocol = if i == "0" then "udp" else "tcp";
          address = head unbound.settings.server.interface;
          port = unbound.settings.server.port;
        });
      };
    }
    # WebUI sign-in. 1.x has no built-in client id, and Pocket ID only accepts
    # allow-listed Client ID Metadata Documents, so the WebUI uses the static
    # Pocket ID client `stalwart-webui` (inventory.nix). The recovery admin
    # signs in through Stalwart's own authorization server with that same id,
    # which needs a local OAuthClient allowing the `full` scope.
    {
      "@type" = "upsert";
      object = "OAuthClient";
      matchOn = [ "clientId" ];
      value.webuiclient = {
        clientId = webuiClientId;
        description = "Stalwart WebUI";
        scopes.full = true;
        redirectUris = {
          "https://${fqdn}/admin/oauth/callback" = true;
          "https://${fqdn}/account/oauth/callback" = true;
        };
        postLogoutRedirectUris = {
          "https://${fqdn}/admin/login" = true;
          "https://${fqdn}/account/login" = true;
        };
      };
    }
    {
      "@type" = "upsert";
      object = "Application";
      matchOn = [ "description" ];
      value.webui = {
        description = "Stalwart Web Interface";
        resourceUrl = "https://github.com/stalwartlabs/webui/releases/download/v2/webui.zip";
        urlPrefix = {
          "/admin" = true;
          "/account" = true;
        };
        oauthClientId = webuiClientId;
        oauthScopes."urn:stalwart:oauth:scope:full" = true;
      };
    }
  ];
  planFile = pkgs.writeText "stalwart-plan.ndjson" (
    concatMapStringsSep "\n" (l: builtins.toJSON l) planLines + "\n"
  );

  # Service-account helper. Accounts and credentials are deliberately NOT in the
  # plan above (secrets must never live in the store), but the web UI cannot mint
  # an app password for someone else: App Passwords is a self-service page, and a
  # service account has no login of its own because Pocket ID is the auth
  # directory. The registry API has no such limit - the recovery admin's token
  # carries `impersonate`, so `assert_is_member` accepts any `accountId` and
  # `x:AppPassword/set` mints the credential on the target account directly.
  # Registry methods are the plain JMAP endpoint with an `x:` prefix.
  appAccount = pkgs.writeShellApplication {
    name = "stalwart-app-account";
    runtimeInputs = with pkgs; [
      curl
      jq
    ];
    text = ''
      usage() {
        cat >&2 <<'EOF'
      usage: stalwart-app-account <name>[@domain] [--ip ADDR|CIDR]...
             stalwart-app-account <name>[@domain] --list
             stalwart-app-account <name>[@domain] --revoke <id>

      Creates the account if missing, then prints a fresh app password. Repeat
      --ip to restrict the credential to those clients. Must run as root on the
      mail host (reads the admin password from clan vars).
      EOF
        exit 2
      }

      target="" mode=mint revoke=""
      ips=()
      while [ $# -gt 0 ]; do
        case "$1" in
          --ip) ips+=("''${2:?--ip needs a value}"); shift 2 ;;
          --list) mode=list; shift ;;
          --revoke) mode=revoke; revoke="''${2:?--revoke needs an id from --list}"; shift 2 ;;
          -h|--help) usage ;;
          -*) echo "unknown flag: $1" >&2; usage ;;
          *) target="$1"; shift ;;
        esac
      done
      [ -n "$target" ] || usage
      case "$target" in
        *@*) name="''${target%@*}"; domain="''${target#*@}" ;;
        *) name="$target"; domain="${cfg.primaryDomain}" ;;
      esac
      email="$name@$domain"

      pw="$(cat ${config.clan.core.vars.generators."stalwart-admin".files."password".path})"

      die() {
        echo "stalwart-app-account: $*" >&2
        exit 1
      }

      # One JMAP method call in, its result out. JMAP reports failures inside a
      # 200 response, so the method name has to be checked, not the HTTP status.
      api() {
        local out
        out="$(curl -sS --fail-with-body -u "admin:$pw" -H 'Content-Type: application/json' \
          -X POST http://127.0.0.1:8080/jmap/ \
          -d "$(jq -cn --arg m "$1" --argjson a "$2" \
                '{using:["urn:ietf:params:jmap:core","urn:stalwart:jmap"],methodCalls:[[$m,$a,"c0"]]}')")" \
          || die "request failed: $out"
        [ "$(jq -r '.methodResponses[0][0]' <<<"$out")" != error ] \
          || die "$(jq -r '.methodResponses[0][1] | "\(.type): \(.description // "")"' <<<"$out")"
        jq -c '.methodResponses[0][1]' <<<"$out"
      }

      # Destroy app passwords by id; a no-op when called with none.
      revoke_ids() {
        [ $# -gt 0 ] || return 0
        local ids out
        ids="$(printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(length > 0))')"
        out="$(api x:AppPassword/set \
          "$(jq -cn --arg a "$account_id" --argjson d "$ids" '{accountId:$a,destroy:$d}')")"
        jq -e --argjson d "$ids" '((.destroyed // []) | length) == ($d | length)' <<<"$out" >/dev/null \
          || die "not revoked: $(jq -r --argjson d "$ids" '($d - (.destroyed // [])) | join(", ")' <<<"$out")"
      }

      account_id="$(api x:Account/get '{"properties":["id","emailAddress"]}' \
        | jq -r --arg e "$email" 'first(.list[] | select(.emailAddress == $e) | .id) // ""')"

      if [ -z "$account_id" ]; then
        [ "$mode" = mint ] || die "no such account: $email"
        domain_id="$(api x:Domain/get '{"properties":["id","name"]}' \
          | jq -r --arg d "$domain" 'first(.list[] | select(.name == $d) | .id) // ""')"
        [ -n "$domain_id" ] || die "domain not hosted here: $domain"
        # emailAddress is server-set (derived from name + domainId); sending it is rejected.
        created="$(api x:Account/set "$(jq -cn --arg n "$name" --arg d "$domain_id" \
          '{create:{n0:{"@type":"User",name:$n,domainId:$d,roles:{"@type":"User"}}}}')")"
        account_id="$(jq -r '.created.n0.id // ""' <<<"$created")"
        [ -n "$account_id" ] \
          || die "$(jq -r '.notCreated.n0.description // "account creation failed"' <<<"$created")"
        echo "created account $email" >&2
      fi

      case "$mode" in
        list)
          api x:AppPassword/get "$(jq -cn --arg a "$account_id" '{accountId:$a}')" \
            | jq -r '.list[] | [.id, .createdAt, (.allowedIps | keys | join(","))] | @tsv'
          ;;
        revoke)
          revoke_ids "$revoke"
          echo "revoked $revoke ($email)" >&2
          ;;
        mint)
          allowed="$(printf '%s\n' ''${ips[@]+"''${ips[@]}"} \
            | jq -Rsc 'split("\n") | map(select(length > 0) | {key:., value:true}) | from_entries')"
          mapfile -t old < <(api x:AppPassword/get \
            "$(jq -cn --arg a "$account_id" '{accountId:$a}')" | jq -r '.list[].id')

          # Mint BEFORE revoking, so a failure here leaves the account's current
          # credential working. The one case that cannot be ordered that way is a
          # full quota - and those are exactly the credentials being replaced, so
          # drop them and retry once.
          revoked=''${#old[@]}
          secret=""
          for attempt in 1 2; do
            # description is a required field; the account name is all it can say.
            minted="$(api x:AppPassword/set \
              "$(jq -cn --arg a "$account_id" --arg l "$name" --argjson i "$allowed" \
                 '{accountId:$a,create:{n0:{description:$l,allowedIps:$i}}}')")"
            secret="$(jq -r '.created.n0.secret // ""' <<<"$minted")"
            [ -z "$secret" ] || break
            [ "$attempt" = 1 ] && [ ''${#old[@]} -gt 0 ] \
              || die "$(jq -r '.notCreated.n0.description // "could not create app password"' <<<"$minted")"
            revoke_ids "''${old[@]}"
            old=()
          done

          revoke_ids ''${old[@]+"''${old[@]}"}
          [ "$revoked" -eq 0 ] || echo "replaced $revoked previous app password(s)" >&2
          echo "$secret"
          ;;
      esac
    '';
  };
in
{

  options.pinpox.services.mail = {
    enable = mkEnableOption "Stalwart 1.x mail server (with Bulwark webmail)";

    webmail = mkOption {
      type = types.bool;
      default = true;
      description = "Serve the Bulwark webmail (JMAP client for Stalwart) on ${webmailHost}.";
    };

    primaryDomain = mkOption {
      type = types.str;
      default = "megaclan3000.de";
      description = ''
        Primary mail domain: used as the OIDC directory's usernameDomain (OIDC
        users whose username has no '@' become <username>@<primaryDomain>) and
        as SystemSettings.defaultDomainId. Must be a key in `domains`.
      '';
    };

    domains = mkOption {
      description = "Mail domains this server hosts, each with an optional catch-all, alias domains and blocked recipients.";
      default = {
        "megaclan3000.de".catchAll = "pinpox@megaclan3000.de";
      };
      example = literalExpression ''
        {
          "megaclan3000.de".catchAll = "pinpox@megaclan3000.de";
          "lislon.example" = {
            catchAll = "lislon@lislon.example";
            aliases = [ "lislon.de" ];
            blocked = [ "leaked-to-spammers" ];
          };
        }
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            catchAll = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Catch-all address receiving mail to unknown recipients in this domain.";
            };
            aliases = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Alias domain names that map onto this domain.";
            };
            blocked = mkOption {
              # Restricted charset: the names are spliced into a Sieve string list.
              type = types.listOf (types.strMatching "[A-Za-z0-9._+-]+");
              default = [ ];
              example = [ "shop-that-leaked" ];
              description = ''
                Local parts in this domain refused at SMTP RCPT time with 550.
                Checked before catch-all resolution, so this blocks addresses
                that only exist through the catch-all.
              '';
            };
          };
        }
      );
    };

    accounts = mkOption {
      default = { };
      description = ''
        Local user principals to pre-create so one OIDC identity can OWN (send
        as) addresses in several domains. matchOn name+domainId hits the
        OIDC-provisioned account and aliases are additive, so this only adds the
        alias addresses; receiving anything else is handled by the domains'
        catch-alls. An account that owns a domain's catch-all may also send over
        SMTP from any address in that domain and its alias domains.
      '';
      example = literalExpression ''
        {
          pinpox = {
            domain = "megaclan3000.de";
            aliasDomains = [ "domain2.tld" "domain3.tld" ];
            extraAddresses = [ "mail@domain2.tld" "git@domain2.tld" ];
          };
        }
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            domain = mkOption {
              type = types.str;
              description = "Primary domain of the account (address is <name>@<domain>).";
            };
            aliasDomains = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Domains in which <name>@<domain> is an owned alias (send-as).";
            };
            extraAddresses = mkOption {
              type = types.listOf (types.strMatching "[^@]+@[^@]+");
              default = [ ];
              description = ''
                Further owned addresses (send-as), each in a hosted domain. Use
                this for local parts other than the account name; mail to them
                is delivered to this account directly.
              '';
            };
          };
        }
      );
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = hasAttr cfg.primaryDomain cfg.domains;
          message = "pinpox.services.mail.primaryDomain (\"${cfg.primaryDomain}\") must be one of the configured domains: ${concatStringsSep ", " (attrNames cfg.domains)}.";
        }
        {
          # Owned aliases reference their Domain by #localId, which only exists
          # for hosted domains.
          assertion = all (d: hasAttr d cfg.domains) (
            concatLists (
              mapAttrsToList (
                _: a: a.aliasDomains ++ map (addr: last (splitString "@" addr)) a.extraAddresses
              ) cfg.accounts
            )
          );
          message = "pinpox.services.mail.accounts: every aliasDomain and extraAddresses domain must be one of the configured domains: ${concatStringsSep ", " (attrNames cfg.domains)}.";
        }
        {
          assertion = unbound.enable;
          message = "pinpox.services.mail: Stalwart resolves via the local unbound from the clan dm-dns service, which is not enabled on this host.";
        }
      ];

      services.unbound.settings.forward-zone = mkForce [ ];

      # Certificate for the MAIL protocol ports (SMTP/IMAP), obtained by lego via
      # HTTP-01 (challenge served by Caddy on :80) and consumed by Stalwart. The
      # web UI/JMAP is fronted by Caddy, which manages its OWN cert (below), so
      # Caddy never depends on this cert -> no bootstrap deadlock.
      security.acme.certs.${fqdn} = {
        webroot = "/var/lib/acme/acme-challenge";
        reloadServices = [ "stalwart.service" ];
      };

      services.caddy.virtualHosts = {
        # lego HTTP-01 responder + HTTPS redirect.
        "http://${fqdn}".extraConfig = mailHttpConfig;

        # Reverse proxy for JMAP + web admin on standard 443. Caddy terminates
        # TLS and forwards plain HTTP to Stalwart's loopback HTTP listener. Caddy
        # auto-issues its own cert via TLS-ALPN; disabling the HTTP challenge
        # keeps it off the :80 path lego uses for the mail-port cert above.
        "${fqdn}".extraConfig = ''
          tls {
            issuer acme {
              disable_http_challenge
            }
          }
          encode zstd gzip
          reverse_proxy 127.0.0.1:8080
        '';
      }
      # One autoconfig/autodiscover vhost pair per hosted domain, so entering an
      # address on a phone or in Thunderbird finds the settings automatically.
      // listToAttrs (
        concatMap (d: [
          {
            name = "autoconfig.${d}";
            value.extraConfig = discoveryProxy;
          }
          {
            name = "autodiscover.${d}";
            value.extraConfig = discoveryProxy;
          }
        ]) (attrNames cfg.domains)
      );

      # Fallback administrator (STALWART_RECOVERY_ADMIN=admin:<pw>). Stalwart accepts
      # it for password login in normal operation too; the reconciler uses it to
      # talk to the admin API and we use it to reach the web admin. A random
      # passphrase is generated; the plaintext is kept for login, plus a ready
      # EnvironmentFile line for the service.
      clan.core.vars.generators."stalwart-admin" = {
        files."password" = { };
        files."recovery-env" = { };
        runtimeInputs = with pkgs; [
          coreutils
          xkcdpass
        ];
        script = ''
          pw=$(xkcdpass --numwords 5 --delimiter - --count 1)
          printf '%s' "$pw" > "$out"/password
          printf 'STALWART_RECOVERY_ADMIN=admin:%s\n' "$pw" > "$out"/recovery-env
        '';
      };

      # This service stores a potentially large amount of data, so a static user
      # (not DynamicUser) avoids re-chowning the store on every restart.
      users.users.stalwart = {
        isSystemUser = true;
        group = "stalwart";
      };
      users.groups.stalwart = { };

      # Only the mail protocol ports are exposed. JMAP + web admin are reached
      # through Caddy (https://${fqdn}) -> loopback HTTP listener (:8080). These
      # match the listeners Stalwart seeds by default (implicit TLS); STARTTLS
      # ports (587/143) are intentionally omitted.
      networking.firewall.allowedTCPPorts = [
        25 # SMTP (inbound)
        465 # submissions (implicit TLS)
        993 # IMAPS (implicit TLS)
      ];

      systemd.services.stalwart = {
        description = "Stalwart Server";
        wantedBy = [ "multi-user.target" ];
        after = [
          "local-fs.target"
          "network.target"
          "acme-${fqdn}.service"
          "unbound.service"
        ];
        wants = [
          "acme-${fqdn}.service"
          "unbound.service"
        ];

        # The web UI bundle is unpacked once at startup into a TempDir and every
        # request then READS those files off disk (WebApplications::unpack_all /
        # ::serve, crates/common/src/manager/application.rs). Under PrivateTmp
        # that lands in /tmp, which systemd-tmpfiles-clean prunes daily at 10
        # days age - so ~10 days after each restart the chunks nobody fetched
        # recently (the admin panel above all) are deleted underneath the running
        # server and 500 with ENOENT until the next restart. None of systemd's
        # dedicated directory options redirect where a process puts its temp
        # files, so the bundle is moved by pointing Rust's temp_dir() at the
        # RuntimeDirectory below: /run is a tmpfs no cleaner ages out, and it is
        # dropped on stop, which suits a 2 MB bundle re-unpacked from the DB on
        # every start. This is the ONLY thing stalwart writes to the temp dir.
        environment.TMPDIR = "/run/stalwart";

        serviceConfig = {
          Type = "simple";
          LimitNOFILE = 65536;
          KillMode = "process";
          KillSignal = "SIGINT";
          Restart = "on-failure";
          RestartSec = 5;
          SyslogIdentifier = "stalwart";

          ExecStart = "${pkg}/bin/stalwart --config=${configFile}";

          # Fallback-admin credential (read by PID1 before privilege drop).
          EnvironmentFile = config.clan.core.vars.generators."stalwart-admin".files."recovery-env".path;

          # Mail-port TLS cert as systemd credentials: loaded by root before
          # privileges drop, so Stalwart needs no access to /var/lib/acme. The
          # Certificate registry object (reconciler) references these paths.
          LoadCredential = [
            "tls-cert:${certDir}/fullchain.pem"
            "tls-key:${certDir}/key.pem"
          ];

          StateDirectory = "stalwart";
          CacheDirectory = "stalwart";
          # Backs TMPDIR above (the unpacked web UI bundle); tmpfs, wiped on stop.
          RuntimeDirectory = "stalwart";
          # Stalwart's default tracer writes to /var/log/stalwart; ProtectSystem
          # =strict makes that read-only, so without this the log silently goes
          # nowhere. LogsDirectory creates a writable /var/log/stalwart.
          LogsDirectory = "stalwart";

          User = "stalwart";
          Group = "stalwart";

          # Bind standard privileged ports
          AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
          CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];

          # Hardening (mirrors nixpkgs services.stalwart)
          DeviceAllow = [ "" ];
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          PrivateDevices = true;
          PrivateUsers = false; # incompatible with CAP_NET_BIND_SERVICE
          ProcSubset = "pid";
          PrivateTmp = true;
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          ProtectSystem = "strict";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
          UMask = "0077";
        };
      };

      # Push the declarative registry config into the running server. Stalwart
      # keeps this state in the DB (not the config file), so we converge it with
      # `stalwart-cli apply` after startup. Idempotent; re-runs when the unit or
      # plan changes. Auth uses the fallback admin (STALWART_RECOVERY_ADMIN).
      #
      # The static plan (OIDC directory, domains, accounts, auth) is Nix-generated;
      # the mail-port TLS Certificate + SystemSettings are appended at runtime
      # because the cert carries validity dates read from the lego cert. All ops
      # go in ONE apply so the `#localId` cross-references (`#<domId>`, `#mailcert`,
      # `#pocketid`) resolve. The Certificate references the cert FILES via the
      # stalwart service's LoadCredential paths, so renewal only needs a restart.
      systemd.services.stalwart-reconcile = {
        description = "Reconcile Stalwart registry config";
        after = [ "stalwart.service" ];
        wants = [ "stalwart.service" ];
        wantedBy = [ "multi-user.target" ];
        restartTriggers = [ planFile ];
        path = [
          cli
          pkgs.curl
          pkgs.openssl
          pkgs.jq
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          # Wait for the HTTP admin listener to accept connections.
          for _ in $(seq 1 60); do
            curl -s -o /dev/null http://127.0.0.1:8080/ && break
            sleep 1
          done

          export STALWART_URL="http://127.0.0.1:8080"
          export STALWART_USER="admin"
          STALWART_PASSWORD="$(cat ${
            config.clan.core.vars.generators."stalwart-admin".files."password".path
          })"
          export STALWART_PASSWORD

          plan="$(mktemp)"
          cat ${planFile} > "$plan"

          # Server identity + default domain (defaultDomainId resolves the primary
          # Domain created above via its #<domId> cross-reference).
          jq -cn '{"@type":"update",object:"SystemSettings",value:{defaultHostname:"${fqdn}",defaultDomainId:"#${domId cfg.primaryDomain}"}}' >> "$plan"

          # Mail-port TLS certificate, referenced by file (the stalwart service's
          # LoadCredential paths) rather than embedded, so renewal only needs a
          # restart. Validity dates are read from the lego cert.
          c="${certDir}/cert.pem"
          if [ -r "$c" ]; then
            nb="$(date -u +%Y-%m-%dT%H:%M:%SZ -d "$(openssl x509 -startdate -noout -in "$c" | cut -d= -f2)")"
            na="$(date -u +%Y-%m-%dT%H:%M:%SZ -d "$(openssl x509 -enddate -noout -in "$c" | cut -d= -f2)")"
            iss="$(openssl x509 -issuer -noout -in "$c" | sed 's/^issuer=//')"
            jq -cn --arg nb "$nb" --arg na "$na" --arg iss "$iss" \
              '{"@type":"upsert",object:"Certificate",matchOn:["issuer"],value:{mailcert:{certificate:{"@type":"File",filePath:"/run/credentials/stalwart.service/tls-cert"},privateKey:{"@type":"File",filePath:"/run/credentials/stalwart.service/tls-key"},subjectAlternativeNames:{"${fqdn}":true},notValidBefore:$nb,notValidAfter:$na,issuer:$iss}}}' >> "$plan"
          fi

          stalwart-cli apply --file "$plan"
          rm -f "$plan"

          # Point the default TLS cert at our mail cert. Done as a second step with
          # the resolved id: Certificate has no comparable matchOn key, so a
          # #cross-reference is unreliable.
          if [ -r "$c" ]; then
            certid="$(stalwart-cli query Certificate --json 2>/dev/null \
              | jq -r 'select(.subjectAlternativeNames["${fqdn}"]) | .id' | head -n1)"
            if [ -n "$certid" ]; then
              jq -cn --arg id "$certid" '{"@type":"update",object:"SystemSettings",value:{defaultCertificateId:$id}}' \
                | stalwart-cli apply --stdin
            fi
          fi

          # DKIM keys for domains that have none yet (Manual management never
          # generates them, and a key cannot live in the plan: it is a secret).
          # Created once, in the stored-key DB only; publish the records from
          # the domain's DNS zone in the admin UI afterwards.
          sigs="$(stalwart-cli query DkimSignature --json)"
          doms="$(stalwart-cli query Domain --json)"
          day="$(date -u +%Y%m%d)"
          for name in ${escapeShellArgs (attrNames cfg.domains)}; do
            did="$(jq -r --arg n "$name" 'select(.name == $n) | .id' <<<"$doms")"
            [ -n "$did" ] || continue
            jq -e --arg d "$did" 'select(.domainId == $d)' <<<"$sigs" >/dev/null && continue
            echo "generating DKIM keys for $name"
            for v in "Dkim1RsaSha256 rsa -pkeyopt rsa_keygen_bits:2048" "Dkim1Ed25519Sha256 ed25519"; do
              read -r variant alg opts <<<"$v"
              # shellcheck disable=SC2086
              openssl genpkey -quiet -algorithm "$alg" $opts \
                | jq -Rs --arg d "$did" --arg s "v1-$alg-$day" \
                  '{domainId:$d,selector:$s,stage:"active",privateKey:{"@type":"Text",secret:.}}' \
                | stalwart-cli create "DkimSignature/$variant" --stdin
            done
          done

          # Apply the config to the running server without a restart: some
          # settings (CORS, listeners, TLS) are only read on load. ReloadSettings
          # picks up the registry changes; ReloadTlsCertificates re-reads the cert
          # files (also covers renewal).
          printf '%s\n%s\n' \
            '{"@type":"create","object":"Action","value":{"a":{"@type":"ReloadSettings"}}}' \
            '{"@type":"create","object":"Action","value":{"a":{"@type":"ReloadTlsCertificates"}}}' \
            | stalwart-cli apply --stdin
        '';
      };

      # Backups. RocksDB cannot be copied consistently while Stalwart has it
      # open (its own --export needs the store closed too), so before each
      # restic run the server is stopped for the few seconds a local copy
      # takes, and restic backs up that copy. Inbound SMTP retries meanwhile.
      # Restore: stop stalwart, replace ${dataDir}/store with the snapshot
      # (owned by stalwart:stalwart), start stalwart.
      pinpox.services.restic-client = {
        backup-paths-onsite = [ snapshotDir ];
        backup-paths-offsite = [ snapshotDir ];
      };

      systemd.services.stalwart-snapshot = {
        description = "Copy the Stalwart store for backup";
        serviceConfig.Type = "oneshot";
        script = ''
          mkdir -p ${builtins.dirOf snapshotDir}
          rm -rf ${snapshotDir}.tmp
          systemctl stop stalwart.service
          trap 'systemctl start stalwart.service' EXIT
          cp -a --reflink=auto ${dataDir}/store ${snapshotDir}.tmp
          systemctl start stalwart.service
          trap - EXIT
          rm -rf ${snapshotDir}
          mv ${snapshotDir}.tmp ${snapshotDir}
        '';
      };

      # A oneshot without RemainAfterExit runs again each time it is pulled
      # in, so every backup run gets a fresh copy.
      systemd.services.restic-backups-s3-onsite = {
        wants = [ "stalwart-snapshot.service" ];
        after = [ "stalwart-snapshot.service" ];
      };
      systemd.services.restic-backups-s3-offsite = {
        wants = [ "stalwart-snapshot.service" ];
        after = [ "stalwart-snapshot.service" ];
      };

      # Admin CLI and the service-account helper available in the shell.
      environment.systemPackages = [
        pkg
        cli
        appAccount
      ];
    }

    (mkIf cfg.webmail {
      services.bulwark = {
        enable = true;
        package = pkgs.bulwark;

        # Loopback only; Caddy terminates TLS and reverse-proxies.
        hostname = "127.0.0.1";
        port = 3000;

        settings = {
          jmapServerUrl = jmapUrl;

          # OIDC-only login against Pocket ID. Bulwark runs the browser OAuth flow
          # (public + PKCE client, so no secret to distribute cross-host), obtains
          # a Pocket ID access token, and uses it via OAUTHBEARER against Stalwart's
          # JMAP - which validates it through the pocket-id OIDC directory.
          oauth = {
            enabled = true;
            only = true;
            inherit issuerUrl;
            clientId = oidcClientId;
          };
        };

        # Files (WebDAV file storage) is off: upstream warns large uploads can
        # destabilise Stalwart/RocksDB, and we don't use it. Calendars/contacts
        # (CalDAV/CardDAV) are unaffected.
        policies.features.filesEnabled = false;

        # Sender identities need no config here: Stalwart creates one Identity
        # per address the account owns (accounts.<n>.aliasDomains /
        # extraAddresses) and drops it when the address goes away.
        #
        # Reply from the address a message was sent to. An owned address picks
        # its identity; any other address on a hosted domain (a catch-all hit)
        # is written into From: on top of that domain's identity, whose address
        # Stalwart then uses as envelope MAIL FROM. Needs features.customFromEnabled
        # (on by default). Defaults only: a user's own choice in Settings wins.
        policies.defaults = {
          autoSelectReplyIdentity = true;
          replyIdentityMatch = "domain";
        };
      };

      # Bulwark encrypts its server-side "Stalwart auth context" cookie with
      # SESSION_SECRET. Without it that cookie is never written, so
      # POST /api/account/stalwart/jmap has no upstream credential and answers
      # 401 "Not authenticated" - which is exactly what breaks App Passwords and
      # API Keys under Settings > Security. Mail/calendar/contacts are unaffected
      # because those talk to Stalwart with the browser's own OIDC token.
      clan.core.vars.generators."bulwark-session" = {
        files."secret" = { };
        runtimeInputs = with pkgs; [
          coreutils
          openssl
        ];
        script = ''
          openssl rand -base64 32 | tr -d '\n' > "$out"/secret
        '';
      };

      # The unit runs DynamicUser + ProtectSystem=strict and bind-mounts only
      # /nix/store, so /run/secrets is invisible inside its namespace. Hand the
      # secret over as a systemd credential (read by PID1 as root, exposed to the
      # service user) and point Bulwark at it; SESSION_SECRET_FILE takes
      # precedence over the config.json lookup.
      systemd.services.bulwark = {
        serviceConfig.LoadCredential = [
          "session-secret:${config.clan.core.vars.generators."bulwark-session".files."secret".path}"
        ];
        environment.SESSION_SECRET_FILE = "/run/credentials/bulwark.service/session-secret";
      };

      # HTTPS reverse proxy; Caddy auto-issues the cert for this web-only host.
      # Needs a DNS A/AAAA record for ${webmailHost} pointing at this host.
      #
      # X-Forwarded-Proto split (works around a Next.js quirk, no app patch):
      # Bulwark's next-intl locale rewrite (/ -> /en) on PAGE routes builds an
      # absolute same-origin URL from the request scheme; with xfp=https Next then
      # proxies to its own PLAINTEXT loopback port over TLS -> EPROTO -> HTTP 500.
      # next-intl skips /api and /_next, so those never hit that path. And the
      # OAuth origin is built client-side (window.location) in the browser, so
      # page routes don't need a truthful server-side proto. So: keep xfp=https
      # only for /api/* (where OAuth server code reads it and there's no rewrite),
      # and force xfp=http elsewhere so the self-proxy stays plaintext.
      services.caddy.virtualHosts."${webmailHost}".extraConfig = ''
        encode zstd gzip
        @api path /api/*
        handle @api {
          reverse_proxy 127.0.0.1:3000
        }
        handle {
          reverse_proxy 127.0.0.1:3000 {
            header_up X-Forwarded-Proto http
          }
        }
      '';
    })
  ]);
}
