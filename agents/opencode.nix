{
  pkgs,
  extraPackages ? [ ],
  extraBinaries ? [ ],
  nix ? false,
  nixAccessTokens ? [ ],
}:

# Generic agent interface consumed by pkgs/agent-image.nix and the HM module.
# `binaries` are real /nix/store paths: buildLayeredImage's `contents` copies
# the package closures into the image at exactly these paths, so the policy's
# binaries[] and the provider profile's binaries[] can name them verbatim.
# `bin/opencode` is a launcher that execs the hidden `.opencode-wrapped` ELF;
# OpenShell matches /proc/<pid>/exe, so both paths must be allowed.
let
  inherit (pkgs) lib;
  # Renamed so the rec attrset below can expose it under the same name.
  tokens = nixAccessTokens;
in
rec {
  name = "opencode";

  package = pkgs.opencode;
  tools = [
    pkgs.git
    pkgs.gh
    pkgs.rtk
  ]
  ++ lib.optionals nix [ pkgs.nix ]
  ++ extraPackages;
  baseTools = [
    pkgs.bash
    pkgs.coreutils
    pkgs.cacert
  ];

  bin = "${package}/bin/opencode";
  binaries = [
    bin
    "${package}/bin/.opencode-wrapped"
    "${pkgs.git}/bin/git"
    "${pkgs.gh}/bin/gh"
    "${pkgs.rtk}/bin/rtk"
  ]
  ++ lib.optionals nix [ "${pkgs.nix}/bin/nix" ]
  ++ extraBinaries;
  # Exposed so agent-image can add the single-user config/state dirs without
  # a second option.
  nixEnable = nix;
  # `access-tokens` lines for the image nix.conf. OpenShell provider
  # placeholders (openshell:resolve:env:VAR) are valid here: the gateway
  # rewrites them per binary+endpoint, so no secret is baked in.
  nixAccessTokens = tokens;

  # Location in the *host* home, uploaded into the sandbox by the launcher.
  # auth.json is deliberately absent from the image: OPENCODE_API_KEY arrives
  # as an OpenShell provider placeholder instead.
  configDir = ".config/opencode";

  # Non-interactive entry point; the launcher appends `run <prompt>` when a
  # prompt is given, otherwise starts the TUI.
  subcommand = "run";
}
