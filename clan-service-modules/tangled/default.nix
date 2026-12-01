{ ... }:
{
  _class = "clan.service";
  manifest.name = "tangled";
  manifest.description = "Tangled self-hosted git host (knot).";
  manifest.readme = ''
    knot: self-hosted git repository host (upstream `knot-rs`). Serves HTTP
    behind Caddy and runs its own SSH server for git on `sshPort`, separate
    from the system openssh. The master key unsealing the knot's signing key
    is generated as a clan var.

    Registers against the appview at https://tangled.org and needs to be
    verified once via the appview UI (settings → knots).
  '';
  manifest.categories = [ "Development" ];
  manifest.exports.out = [ "endpoints" ];

  roles.knot = {
    description = "Tangled knot: self-hosted git host (HTTP + SSH).";
    interface =
      { lib, meta, ... }:
      {
        options = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "knot.${meta.domain}";
            description = "Public hostname (fronted by Caddy).";
            example = "knot.example.com";
          };
          redirectFrom = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "git.example.com" ];
            description = ''
              Extra hostnames that redirect to `host`. The knot itself must
              keep `host`: it is its did:web identity, and every repo's DID
              document points at it. DNS for these names is not managed here.
            '';
          };
          owner = lib.mkOption {
            type = lib.types.str;
            default = "did:plc:y6qbagc23y773kp5emhsaoo3";
            description = ''
              DID of the knot owner. Must be registered via /knots on the
              appview before the knot is accepted. Defaults to pinpox.bsky.social.
            '';
            example = "did:plc:qfpnj4og54vl56wngdriaxug";
          };
          handle = lib.mkOption {
            type = lib.types.str;
            default = "pinpox.com";
            description = ''
              Current handle of the owner, shown on the knot homepage. Baked in
              so the page needs no plc.directory lookup to display it.
            '';
            example = "alice.example.com";
          };
          port = lib.mkOption {
            type = lib.types.port;
            default = 5555;
            description = "Loopback HTTP port the knot serves on, behind Caddy.";
          };
          sshPort = lib.mkOption {
            type = lib.types.port;
            default = 2222;
            description = ''
              Port of the knot's own SSH server for git. Opened in the
              firewall. Must not collide with the system openssh.
            '';
          };
          contactEmail = lib.mkOption {
            type = lib.types.str;
            default = "mail@pablo.tools";
            description = "Operator contact email advertised by the knot.";
          };
          mirror = {
            enable = lib.mkEnableOption ''
              mirroring the public, non-fork GitHub repositories of
              `githubUser` onto this knot. New GitHub repositories are picked
              up automatically. Needs an atproto app password (clan vars
              prompt) and creates repos as `owner`
            '';
            githubUser = lib.mkOption {
              type = lib.types.str;
              default = "pinpox";
              description = "GitHub user whose public repositories are mirrored.";
            };
            interval = lib.mkOption {
              type = lib.types.str;
              default = "2min";
              description = ''
                Time between checks. Each check is one GitHub API request
                (usually a 304); unauthenticated requests are limited to 60 per
                hour, 304s included.
              '';
            };
            forks = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              example = [ "rio" ];
              description = ''
                Forks to mirror anyway. Forks are skipped by default, since
                most only exist for a one-off pull request.
              '';
            };
            exclude = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Repositories never to mirror.";
            };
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
        nixosModule = {
          imports = [
            (import ./knot.nix { inherit settings; })
            (import ./mirror.nix { inherit settings; })
            (import ./index.nix { inherit settings; })
          ];
        };
      };
  };
}
