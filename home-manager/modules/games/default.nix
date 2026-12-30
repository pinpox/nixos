{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.pinpox.programs.games;

  # Worms W.M.D (Proton) has no "native resolution" setting: it reads a fixed
  # /W and /H from CommonData/local.cfg. Steam launch option
  #   /home/pinpox/.local/bin/worms-wmd-fit-screen %command%
  # rewrites them to the focused sway output's logical size before starting
  # the game. The last argument of %command% is the game's .exe, which locates
  # the config. Steam's FHS sandbox has no /etc/profiles on PATH, hence the
  # absolute path.
  #
  # Steam LD_PRELOADs its overlay, which needs libGL from the FHS env: Nix
  # store binaries die on it. So the wrapper itself runs on the FHS /bin/sh
  # and calls the Nix tools with LD_PRELOAD cleared, while the game keeps it.
  worms-wmd-set-resolution = pkgs.writeShellApplication {
    name = "worms-wmd-set-resolution";
    runtimeInputs = with pkgs; [
      sway
      jq
      gnused
    ];
    text = ''
      cfg_file="$1"
      [ -f "$cfg_file" ] || exit 0
      size=$(swaymsg -t get_outputs | jq -er '.[] | select(.focused) | "\(.rect.width) \(.rect.height)"')
      read -r w h <<<"$size"
      sed -i -e "s|^/W:.*|/W:$w|" -e "s|^/H:.*|/H:$h|" "$cfg_file"
    '';
  };
  worms-wmd-fit-screen = pkgs.writeScript "worms-wmd-fit-screen" ''
    #!/bin/sh
    for exe; do :; done
    LD_PRELOAD= ${getExe worms-wmd-set-resolution} "''${exe%/*}/CommonData/local.cfg"
    exec "$@"
  '';
in
{
  options.pinpox.programs.games.enable = mkEnableOption "games";
  config = mkIf cfg.enable {
    home.packages = with pkgs; [ retroarch-free ];
    home.file.".local/bin/worms-wmd-fit-screen".source = worms-wmd-fit-screen;
  };
}
