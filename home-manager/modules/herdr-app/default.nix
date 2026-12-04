{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  cfg = config.pinpox.programs.herdr-app;
  c = mapAttrs (_: v: "#${v}") config.pinpox.colors;

  # Same terminal mapping as the noctalia palette. herdr derives its panel
  # colors from these.
  ansi = [
    c.Black
    c.Red
    c.Green
    c.Yellow
    c.Blue
    c.Magenta
    c.Cyan
    c.White
    c.BrightBlack
    c.BrightRed
    c.BrightGreen
    c.BrightYellow
    c.BrightBlue
    c.BrightMagenta
    c.BrightCyan
    c.BrightWhite
  ];
  themes = {
    pinpox-dark = {
      inherit ansi;
      background = c.Black;
      foreground = c.White;
      cursor = c.White;
      selection = c.Blue;
    };
    pinpox-light = {
      inherit ansi;
      background = c.BrightWhite;
      foreground = c.Black;
      cursor = c.Black;
      selection = c.Blue;
    };
  };

  # herdr-core ships its skill one level deeper than pinpox.agentSkills expects
  # (share/skills/herdr-core/herdr-core/SKILL.md). It points the agent at
  # `hc --skill` and `herdr-app --skill`, so the manuals match the installed CLIs.
  herdr-core-skill =
    pkgs.linkFarm "herdr-core-skill" [
      {
        name = "share/skills/herdr-core";
        path = "${pkgs.herdr-core}/share/skills/herdr-core/herdr-core";
      }
    ]
    // {
      skillName = "herdr-core";
    };
in
{
  options.pinpox.programs.herdr-app.enable =
    mkEnableOption "herdr-app themes from pinpox.colors, and the herdr-core agent skill";

  config = mkIf cfg.enable {
    # Picked up live; choose them under Settings > Theme.
    xdg.configFile = mapAttrs' (
      name: theme: nameValuePair "herdr-app/themes/${name}.json" { text = builtins.toJSON theme; }
    ) themes;

    pinpox.agentSkills = [ herdr-core-skill ];
  };
}
