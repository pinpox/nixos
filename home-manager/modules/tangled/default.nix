{
  lib,
  pkgs,
  config,
  flake-self,
  ...
}:
with lib;
let
  cfg = config.pinpox.programs.tangled;
  tangled = flake-self.inputs.tangled.packages.${pkgs.stdenv.hostPlatform.system}.cli;

  # The skill is embedded in the binary with its version filled in, so render
  # it from the installed CLI instead of linking cli/skill/SKILL.md from the
  # source (which still holds the `{{version}}` placeholder).
  tangled-skill =
    pkgs.runCommand "tangled-skill"
      {
        nativeBuildInputs = [ tangled ];
        passthru.skillName = "tangled";
      }
      ''
        mkdir -p $out/share/skills/tangled
        HOME=$TMPDIR tangled skill show > $out/share/skills/tangled/SKILL.md
      '';
in
{
  options.pinpox.programs.tangled.enable =
    mkEnableOption "tangled CLI for Tangled repositories, issues, pull requests and CI";

  config = mkIf cfg.enable {

    # Logins live in the CLI's mutable state (`tangled auth login`), not here.
    home.packages = [ tangled ];

    # Agent skill documenting this CLI, offered to every enabled harness.
    pinpox.agentSkills = [ tangled-skill ];
  };
}
