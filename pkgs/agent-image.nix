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
  # agent image after a nixpkgs/package upgrade. The baked nix.conf counts as
  # contents (its store path is content-addressed), so access-token changes
  # reload the image too.
  imageTag = "${openshell.version}-${
    builtins.substring 0 12 (
      builtins.hashString "sha256" (
        lib.concatStringsSep ":" (map builtins.toString (contents ++ lib.optionals nixEnable [ nixConf ]))
      )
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
  # The agent's access-token lines are OpenShell provider placeholders: the
  # gateway rewrites them for the presenting binary on the profile's
  # endpoints, so the image never contains a real secret.
  nixConf = pkgs.writeText "nix.conf" (
    ''
      experimental-features = nix-command flakes
      sandbox = false
      build-users-group =
    ''
    + lib.concatMapStrings (t: "access-tokens = ${t}\n") (agent.nixAccessTokens or [ ])
  );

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
      # chown to uid 1000 fails inside Nix's build sandbox (EINVAL: the uid is
      # not mapped). Grant write access on the store/state dirs instead; uid
      # 1000 can use a single-user store without owning it.
      chmod 0777 nix nix/store nix/var nix/var/nix nix/var/nix/db nix/var/nix/profiles nix/var/nix/gcroots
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
      pkgs.util-linux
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

      # Per-project host session store. Key by canonical path so projects with
      # the same basename do not share sessions.
      projectKey="$(printf '%s' "$project" | sha256sum | cut -d' ' -f1)"
      sessionRoot="''${XDG_STATE_HOME:-$HOME/.local/state}/openshell-nix/sessions/$projectKey"
      sessionStore="$sessionRoot/opencode"
      mkdir -p "$sessionStore"
      chmod 700 "$sessionRoot" "$sessionStore"
      # Serialize runs for the same project; otherwise the last exit wins.
      exec 9>"$sessionRoot/lock"
      flock 9

      createArgs=(
        --name "$name"
        --from "${imageRef}"
        --policy "${policyFile}"
        --detach
        ${lib.concatMapStringsSep " " (name: ''--provider "${name}"'') providerNames}
        --env XDG_CONFIG_HOME=/sandbox/.config
        --env XDG_DATA_HOME=/sandbox/.local/share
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
      sessionsReady=0
      finish() {
        if (( downloaded == 0 )); then
          downloaded=1
          # The background server owns the SQLite DB and its WAL; stop it so
          # the database is checkpointed before it is copied out.
          "$cli" sandbox exec "$name" -- "${agent.bin}" service stop >/dev/null 2>&1 || true

          projectOk=0
          sessionsOk=0
          echo "Downloading /sandbox/$projectName -> $project" >&2
          if "$cli" sandbox download "$name" "/sandbox/$projectName" "$project"; then
            projectOk=1
          else
            echo "ERROR: project download failed; sandbox '$name' kept for recovery" >&2
          fi

          if (( sessionsReady == 1 )); then
            mkdir -p "$stage/opencode"
            if "$cli" sandbox download "$name" "/sandbox/.local/share/opencode" "$stage/opencode"; then
              newStore="$sessionRoot/opencode.new"
              rm -rf "$newStore"
              mkdir -p "$newStore"
              for f in opencode.db opencode.db-wal; do
                if [[ -f "$stage/opencode/$f" ]]; then
                  cp -p "$stage/opencode/$f" "$newStore/$f"
                fi
              done
              if [[ -d "$stage/opencode/shell" ]]; then
                cp -a "$stage/opencode/shell" "$newStore/shell"
              fi
              if [[ -f "$stage/opencode/opencode.db" || ! -f "$sessionStore/opencode.db" ]]; then
                prevStore="$sessionRoot/opencode.prev"
                rm -rf "$prevStore"
                if [[ -d "$sessionStore" ]]; then mv "$sessionStore" "$prevStore"; fi
                if [[ -f "$newStore/opencode.db" ]]; then
                  mv "$newStore" "$sessionStore"
                else
                  mkdir -p "$sessionStore"
                fi
                rm -rf "$prevStore" "$newStore"
                sessionsOk=1
              else
                echo "ERROR: session database missing from download; sandbox '$name' kept for recovery" >&2
              fi
              rm -rf "$newStore"
            elif [[ ! -f "$sessionStore/opencode.db" ]]; then
              # No prior store and no data directory in the sandbox: nothing to save.
              sessionsOk=1
            else
              echo "ERROR: session download failed; sandbox '$name' kept for recovery" >&2
            fi
          elif [[ ! -f "$sessionStore/opencode.db" ]]; then
            # Upload never completed, so there is no host session data to sync.
            sessionsOk=1
          else
            echo "ERROR: session upload did not complete; sandbox '$name' kept for recovery" >&2
          fi

          if (( projectOk == 1 && sessionsOk == 1 )); then
            if [[ -z "''${OPENSHELL_NIX_KEEP:-}" ]]; then
              "$cli" sandbox delete "$name" || true
            fi
          else
            echo "ERROR: keeping sandbox '$name' for recovery" >&2
          fi
        fi
        rm -rf "$stage"
      }
      trap finish EXIT

      "$cli" sandbox upload "$name" "$project" /sandbox
      if [[ -d "$configDir" ]]; then
        # upload always nests the source basename under DEST; stage a
        # dereferenced copy because HM config symlinks point outside the image.
        cp -rL "$configDir" "$stage/opencode"
        "$cli" sandbox upload "$name" "$stage/opencode" /sandbox/.config
      fi
      if [[ -f "$sessionStore/opencode.db" ]]; then
        "$cli" sandbox upload "$name" "$sessionStore" /sandbox/.local/share
      fi
      sessionsReady=1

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
    nixConf
    policyFile
    policySettings
    launcher
    driverConfigJson
    ;
}
