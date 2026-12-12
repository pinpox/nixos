{
  lib,
  pkgs,
  config,
  flake-inputs,
  ...
}:
with lib;
let
  cfg = config.pinpox.programs.zellij;

  # jj-tree: sidebar with the jj change graph of every project, one zellij
  # session per jj workspace. Ships the plugin and the `jjt` CLI it drives
  # (and agent hooks call), which must be on the zellij server's PATH.
  jj-tree = flake-inputs.zellij-workspaces.packages.${pkgs.stdenv.hostPlatform.system}.default;
in
{
  options.pinpox.programs.zellij.enable = mkEnableOption "zellij terminal mutliplexer";

  config = mkIf cfg.enable {
    programs.zellij = {

      enable = true;

      # Don't auto-start zellij on new shells
      enableZshIntegration = false;

      settings = {

        keybinds.unbind = "Ctrl q";

        default_layout = "jj-node";
        session_serialization = false;
        show_startup_tips = false;
        simplified_ui = true;

        # 0.45.0+ enters Scroll mode on mouse scroll-up, so typing hits
        # scroll-mode bindings (e.g. `s` = search). Restore the old behaviour:
        # stay in Normal mode, typing snaps back to the bottom.
        scroll_mode_sync = false;

        theme = "custom";
        themes.custom = {
          fg = "#${config.pinpox.colors.White}";
          bg = "#${config.pinpox.colors.BrightBlack}";
          black = "#${config.pinpox.colors.Black}";
          red = "#${config.pinpox.colors.Red}";
          green = "#${config.pinpox.colors.Green}";
          yellow = "#${config.pinpox.colors.BrightYellow}";
          blue = "#${config.pinpox.colors.Blue}";
          magenta = "#${config.pinpox.colors.Magenta}";
          cyan = "#${config.pinpox.colors.Cyan}";
          white = "#${config.pinpox.colors.White}";
          orange = "#${config.pinpox.colors.Yellow}";
        };
      };
    };

    # Layout of the first session (default_layout); sessions jj-tree creates
    # get the same layout from the plugin itself. The plugin is loaded from a
    # stable path: zellij keys granted permissions by that path, so they
    # survive plugin updates.
    xdg.configFile."zellij/layouts/jj-node.kdl".source =
      "${jj-tree}/share/zellij/layouts/jj-node.kdl";
    xdg.configFile."zellij/plugins/jj-tree.wasm".source =
      "${jj-tree}/share/zellij/plugins/jj-tree.wasm";

    home.packages = [ jj-tree ];
  };
}
