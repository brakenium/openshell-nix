{
  pkgs,
  extraPackages ? [ ],
  extraBinaries ? [ ],
}:

# Generic agent interface consumed by pkgs/agent-image.nix and the HM module.
# `binaries` are real /nix/store paths: buildLayeredImage's `contents` copies
# the package closures into the image at exactly these paths, so the policy's
# binaries[] and the provider profile's binaries[] can name them verbatim.
rec {
  name = "opencode";

  package = pkgs.opencode;
  tools = [
    pkgs.git
    pkgs.gh
    pkgs.rtk
  ]
  ++ extraPackages;
  baseTools = [
    pkgs.bash
    pkgs.coreutils
    pkgs.cacert
  ];

  bin = "${package}/bin/opencode";
  binaries = [
    bin
    "${pkgs.git}/bin/git"
    "${pkgs.gh}/bin/gh"
    "${pkgs.rtk}/bin/rtk"
  ]
  ++ extraBinaries;

  # Location in the *host* home, uploaded into the sandbox by the launcher.
  # auth.json is deliberately absent from the image: OPENCODE_API_KEY arrives
  # as an OpenShell provider placeholder instead.
  configDir = ".config/opencode";

  # Non-interactive entry point; the launcher appends `run <prompt>` when a
  # prompt is given, otherwise starts the TUI.
  subcommand = "run";
}
