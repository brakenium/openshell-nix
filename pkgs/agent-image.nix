{
  pkgs,
  openshell,
  agent,
  policy,
  settings ? { },
  providerNames ? [ "opencode-go" ],
}:

# Agent OCI image + launcher. No bind mount and no auth material by default:
# the project is uploaded to /sandbox, the agent runs there, and changes are
# downloaded back. The opt-in `mounts` setting bypasses that isolation.
# `providerNames = [ ]` attaches no provider (omit --provider); each name adds
# its own repeatable --provider flag.
let
  inherit (pkgs) lib;
  imageName = "openshell/${agent.name}";
  contents = [ agent.package ] ++ agent.tools ++ agent.baseTools;
  # The tag must change with the image contents: the setup script only loads
  # images whose tag is missing, and a stable tag would keep serving a stale
  # agent image after a nixpkgs/package upgrade.
  imageTag = "${openshell.version}-${
    builtins.substring 0 12 (
      builtins.hashString "sha256" (lib.concatStringsSep ":" (map builtins.toString contents))
    )
  }";
  imageRef = "${imageName}:${imageTag}";

  # two pinned hashes, one per arch, for the same multi-arch
  # index digest. Ceiling: a new base image digest needs both hashes refreshed
  # (fakeHash probe on dockerTools.pullImage for each arch).
  baseHash =
    {
      amd64 = "sha256-Mk0I+FXRBDjH5NuG9os6LdADs0jCggAuioZKulG9OE4=";
      arm64 = "sha256-922yLS/NM3LWnklDfeHvCS1CvMtofSmqNbbpDYS3d7Y=";
    }
    .${pkgs.stdenv.hostPlatform.go.GOARCH};

  base = pkgs.dockerTools.pullImage {
    imageName = "nvcr.io/nvidia/base/ubuntu";
    imageDigest = "sha256:83f1b064a50512287718d82b40a56aa22f8bf79d3031aa966cc82ae863bfa01d";
    sha256 = baseHash;
    finalImageTag = "24.04";
  };

  nixEnable = agent.nixEnable or false;
  nixConf = pkgs.writeText "nix.conf" ''
    experimental-features = nix-command flakes
    sandbox = false
    build-users-group =
  '';

  image = pkgs.dockerTools.buildLayeredImage {
    name = imageName;
    tag = imageTag;
    fromImage = base;
    inherit contents;
    # OpenShell runs the agent as uid 1000 (ubuntu). Single-user Nix needs
    # /nix writable by that user, so seed the store/state dirs and hand them
    # over in the customization layer.
    extraCommands = lib.optionalString nixEnable ''
      mkdir -p etc/nix nix/store nix/var/nix/db nix/var/nix/profiles nix/var/nix/gcroots
      cp ${nixConf} etc/nix/nix.conf
      chmod 0444 etc/nix/nix.conf
      chown -R 1000:1000 nix
    '';
    config = {
      WorkingDir = "/sandbox";
      Entrypoint = [ agent.bin ];
      Env = [
        "PATH=${lib.makeBinPath ([ agent.package ] ++ agent.tools ++ agent.baseTools)}:/usr/bin:/bin"
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      ]
      ++ lib.optionals nixEnable [ "NIX_CONF_DIR=/etc/nix" ];
    };
  };

  mounts = settings.mounts or [ ];
  policySettings = {
    agentBin = agent.bin;
    inherit (agent) binaries;
  }
  // lib.removeAttrs settings [ "mounts" ];
  policyFile = pkgs.writeText "openshell-${agent.name}-policy.yaml" (
    policy.toYAML (policy.mkPolicy policySettings)
  );

  # RFC 0006 ignores the non-selected driver block, so emit both keys: mounts
  # then work regardless of which driver the gateway runs.
  driverMounts = map (m: {
    type = "bind";
    inherit (m) source;
    inherit (m) target;
    read_only = m.readOnly;
  }) mounts;
  driverConfigJson = builtins.toJSON {
    podman.mounts = driverMounts;
    docker.mounts = driverMounts;
  };

  launcher = pkgs.writeShellApplication {
    name = "${agent.name}-openshell";
    runtimeInputs = [
      openshell.cli
      pkgs.coreutils
    ];
    text = ''
      cli="${openshell.cli}/bin/openshell"
      # Canonical absolute path: upload/download both key off its basename.
      project="$(cd "''${OPENSHELL_NIX_PROJECT:-$PWD}" && pwd -P)"
      projectName="$(basename "$project")"
      # Sandbox names are capped at 19 chars (19+2+19+2+19 fits the 63-char
      # composite service hostname) and must be DNS-1123 labels.
      prefix="${lib.substring 0 3 agent.name}-"
      slug="$(basename "$project" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | tr -s '-')"
      slug="''${slug#-}"
      slug="''${slug%-}"
      pid="$$"
      room=$(( 19 - ''${#prefix} - 1 - ''${#pid} ))
      if (( room > 0 )); then
        slug="''${slug:0:room}"
        slug="''${slug%-}"
      else
        slug=""
      fi
      if [[ -n "$slug" ]]; then
        name="''${prefix}''${slug}-''${pid}"
      else
        name="''${prefix}''${pid}"
      fi
      configDir="$HOME/${agent.configDir}"

      createArgs=(
        --name "$name"
        --from "${imageRef}"
        --policy "${policyFile}"
        --detach
        ${lib.concatMapStringsSep " " (name: ''--provider "${name}"'') providerNames}
        --env XDG_CONFIG_HOME=/sandbox/.config
        --env OPENCODE_DISABLE_AUTOUPDATE=1
        --env OPENCODE_DISABLE_MODELS_FETCH=1
      )
      ${
        if mounts == [ ] then
          ""
        else
          ''
            createArgs+=(--driver-config-json ${lib.escapeShellArg driverConfigJson})
          ''
      }

      "$cli" sandbox create "''${createArgs[@]}"

      # Install cleanup before any upload: a failed upload must not leak the
      # sandbox. Always bring changes back, even when a later step fails.
      stage="$(mktemp -d)"
      downloaded=0
      finish() {
        rm -rf "$stage"
        if (( downloaded == 0 )); then
          downloaded=1
          echo "Downloading /sandbox/$projectName -> $project" >&2
          if "$cli" sandbox download "$name" "/sandbox/$projectName" "$project"; then
            if [[ -z "''${OPENSHELL_NIX_KEEP:-}" ]]; then
              "$cli" sandbox delete "$name" || true
            fi
          else
            echo "ERROR: download failed; sandbox '$name' kept for recovery" >&2
          fi
        fi
      }
      trap finish EXIT

      "$cli" sandbox upload "$name" "$project" /sandbox
      if [[ -d "$configDir" ]]; then
        # upload always nests the source basename under DEST; stage a
        # dereferenced copy because HM config symlinks point outside the image.
        cp -rL "$configDir" "$stage/opencode"
        "$cli" sandbox upload "$name" "$stage/opencode" /sandbox/.config
      fi

      cmd=( "${agent.bin}" )
      if (( $# > 0 )); then cmd+=( "${agent.subcommand}" "$@" ); fi
      "$cli" sandbox exec "$name" --workdir "/sandbox/$projectName" -- "''${cmd[@]}"
    '';
  };
in
{
  inherit
    base
    image
    imageName
    imageTag
    imageRef
    policyFile
    policySettings
    launcher
    driverConfigJson
    ;
}
