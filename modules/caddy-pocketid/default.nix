{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.pinpox.services.caddy-pocketid;
in
{
  options.pinpox.services.caddy-pocketid.enable = lib.mkEnableOption ''
    Caddy built with the caddy-pocketid plugin, which provides the
    `pocketid_auth` (browser login against Pocket ID) and `pocketid_bearer`
    (access tokens for MCP clients) directives
  '';

  config = lib.mkIf cfg.enable {
    # The hash covers caddy and every plugin's vendored dependencies, so it
    # changes whenever the plugin version or nixpkgs' caddy version changes:
    # set it to lib.fakeHash, build, and copy the hash from the error.
    services.caddy.package = pkgs.caddy.withPlugins {
      plugins = [ "github.com/pdeslaur/caddy-pocketid@v0.5.1" ];
      hash = "sha256-0XCcQvTyCi1JbJ7NkPfrXM7YMRPWKAOa1YAnONTuK84=";
    };
  };
}
