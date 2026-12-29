{
  openshellFor,
  githubMcpAuthFor,
  agentFor,
  agentImageFor,
  policy,
  pkgsFor,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.opencode.openshell;
  openshell = openshellFor pkgs;
  # Everything inside the agent image uses this flake's nixpkgs input, which
  # consumers can pin via `inputs.openshell-nix.inputs.nixpkgs.follows`.
  flakePkgs = pkgsFor pkgs.system;
  agentPkgs = flakePkgs;
  githubMcpAuth = githubMcpAuthFor flakePkgs;
  agentExtras = {
    extraPackages =
      lib.optionals cfg.mcp.github.enable [ githubMcpAuth ]
      ++ lib.optionals cfg.mcp.nix.enable [ cfg.mcp.nix.package ]
      ++ lib.optionals cfg.mcp.opentofu.enable [ cfg.mcp.opentofu.package ]
      ++ cfg.agent.extraPackages;
    extraBinaries =
      lib.optionals cfg.mcp.github.enable [ (lib.getExe flakePkgs.github-mcp-server) ]
      ++ lib.optionals cfg.mcp.nix.enable [ (lib.getExe cfg.mcp.nix.package) ]
      ++ lib.optionals cfg.mcp.opentofu.enable [ (lib.getExe cfg.mcp.opentofu.package) ]
      ++ cfg.agent.extraBinaries;
    nix = cfg.agent.nix.enable;
    # Baked into the image nix.conf as `access-tokens` lines: the gateway
    # resolves this placeholder for the nix binary via githubNixProfile.
    nixAccessTokens = lib.optionals githubNixEnabled [
      "github.com=openshell:resolve:env:GITHUB_NIX_PERSONAL_ACCESS_TOKEN"
    ];
  };
  agent = agentFor agentPkgs agentExtras;

  # mcp-nixos from this flake's nixpkgs input tracks the upstream fastmcp
  # breakage: fastmcp 3.4.7 fails its own test suite, which breaks the
  # mcp-nixos build (nixpkgs#607352; fix tracked in nixpkgs#563493). Same
  # detection as nixconfig's user/apps/mcp.nix pin: the default stays the
  # unstable package either way, but a warning points consumers overriding
  # mcp.nix.package at the breakage while it lasts. Evaluation never fails
  # on this.
  nixpkgsFastmcp = flakePkgs.python3Packages.fastmcp;
  mcpNixFixedUpstream =
    lib.versionAtLeast nixpkgsFastmcp.version "4"
    || builtins.elem "test_storage_data_structure" (nixpkgsFastmcp.disabledTests or [ ]);
  mcpNixDefault =
    if mcpNixFixedUpstream then
      flakePkgs.mcp-nixos
    else
      lib.warn
        "openshell-nix: the mcp.nix default package (mcp-nixos from this flake's nixpkgs input) is currently broken upstream: fastmcp 3.4.7 fails its own test suite, which breaks the mcp-nixos build (nixpkgs#607352; fix tracked in nixpkgs#563493). Override programs.opencode.openshell.mcp.nix.package with a known-good build, e.g. mcp-nixos from a stable nixpkgs."
        flakePkgs.mcp-nixos;

  str = lib.types.str;
  bool = lib.types.bool;
  port = lib.types.port;

  exceptionType = lib.types.submodule {
    options = {
      host = lib.mkOption {
        type = lib.types.nullOr str;
        default = null;
        description = "Override host for this exception (default: zone host with `**` replaced by the exception name).";
      };
      port = lib.mkOption {
        type = lib.types.nullOr port;
        default = null;
      };
      path = lib.mkOption {
        type = str;
        default = "/**";
      };
      protocol = lib.mkOption {
        type = lib.types.enum [
          "rest"
          "mcp"
        ];
        default = "rest";
      };
      access = lib.mkOption {
        type = lib.types.enum [
          "read-only"
          "read-write"
          "full"
          "gitFetch"
          "gitPush"
        ];
        default = "read-only";
        description = "read-only/read-write/full are access presets; gitFetch is GET-only plus git-upload-pack, gitPush adds git-receive-pack.";
      };
    };
  };

  zoneType = lib.types.submodule {
    options = {
      host = lib.mkOption {
        type = str;
        description = "DNS glob, at least 3 labels; `**` only as the whole first label.";
      };
      port = lib.mkOption {
        type = port;
        default = 443;
      };
      default = lib.mkOption {
        type = lib.types.enum [
          "deny"
          "allow"
        ];
        default = "deny";
      };
      exceptions = lib.mkOption {
        type = lib.types.attrsOf exceptionType;
        default = { };
      };
    };
  };

  serviceType = lib.types.submodule {
    options = {
      host = lib.mkOption { type = str; };
      port = lib.mkOption { type = port; };
      allowedIps = lib.mkOption {
        type = lib.types.listOf str;
        default = [ ];
        description = "Private ranges to add to the shared allowed_ips list.";
      };
      protocol = lib.mkOption {
        type = lib.types.enum [
          "rest"
          "mcp"
        ];
        default = "rest";
      };
      access = lib.mkOption {
        type = lib.types.enum [
          "read-only"
          "read-write"
          "full"
        ];
        default = "read-write";
      };
    };
  };

  mountType = lib.types.submodule {
    options = {
      source = lib.mkOption { type = str; };
      target = lib.mkOption { type = str; };
      readOnly = lib.mkOption {
        type = bool;
        default = true;
      };
    };
  };

  # Built-in read-only allowances for opencode's model catalog and plugin
  # install (%2F scoped-package paths). Consumers add or override zones via
  # `policy.zones`; internal merging keeps these when consumer zones are set.
  # `agent.nix.enable` adds the hosts flake evaluation needs: github.com
  # tarballs (which 302-redirect to codeload.github.com) and cache.nixos.org
  # substitutes, the cache shared with `mcp.nix.enable` (mcp-nixos's NixHub
  # tool checks binary-cache presence via cache.nixos.org narinfo requests).
  # `mcp.nix.enable` / `mcp.opentofu.enable` add read-only zones for their
  # fixed upstream API hosts only while the matching server is on; the
  # search.nixos.org zone carries a write exception for the Elasticsearch
  # backend paths mcp-nixos POSTs to (`/_search`, `/_count`).
  allowZone = host: {
    inherit host;
    port = 443;
    default = "allow";
    exceptions = { };
  };

  defaultZones = {
    "models-opencode" = allowZone "models.opencode.ai";
    "npm-registry" = allowZone "registry.npmjs.org";
  }
  # Nix egress is opt-in with the Nix agent itself, so non-Nix consumers keep
  # the default-deny posture; write-style git exceptions stay opt-in.
  // lib.optionalAttrs cfg.agent.nix.enable {
    "nix-github" = allowZone "github.com";
    "nix-codeload" = allowZone "codeload.github.com";
  }
  # Both Nix users need the binary cache: the agent's Nix for substitutes,
  # mcp-nixos for its NixHub binary-cache status tool.
  // lib.optionalAttrs (cfg.agent.nix.enable || cfg.mcp.nix.enable) {
    "nix-cache" = allowZone "cache.nixos.org";
  }
  # mcp-nixos uses plain GET/HEAD for these hosts except the search.nixos.org
  # backend, where stats and flake search POST to Elasticsearch endpoints.
  // lib.optionalAttrs cfg.mcp.nix.enable {
    "nix-search" = {
      host = "search.nixos.org";
      port = 443;
      default = "allow";
      exceptions = {
        search-backend = {
          path = "/backend/**";
          access = "read-write";
        };
      };
    };
    "nix-community" = allowZone "nix-community.github.io";
    "nix-darwin" = allowZone "nix-darwin.github.io";
    "flakehub" = allowZone "api.flakehub.com";
    "nvf" = allowZone "nvf.notashelf.dev";
    "nixos-wiki" = allowZone "wiki.nixos.org";
    "nix-dev" = allowZone "nix.dev";
    "noogle" = allowZone "noogle.dev";
    "devbox-search" = allowZone "search.devbox.sh";
  }
  // lib.optionalAttrs cfg.mcp.opentofu.enable {
    "opentofu-registry" = allowZone "api.opentofu.org";
  };

  # HM submodule values are plain attrsets, but `null` defaults must be
  # dropped so lib/policy.nix's `or` fallbacks still apply.
  cleanZones = lib.mapAttrs (_: z: {
    inherit (z) host port default;
    exceptions = lib.mapAttrs (
      _: e:
      lib.filterAttrs (_: v: v != null) {
        host = e.host or null;
        port = e.port or null;
        path = e.path or null;
        protocol = e.protocol or null;
        access = e.access or null;
      }
    ) z.exceptions;
  }) (defaultZones // cfg.policy.zones);

  provider = cfg.policy.providers.opencode-go;
  githubEndpoint = {
    host = "api.github.com";
    port = 443;
  };
  # The GitHub provider needs a credential file: github-mcp-server-auth only
  # accepts the injected token, so without one the MCP server cannot authenticate.
  githubProviderEnabled = cfg.mcp.github.enable && cfg.credentialEnvFile != null;

  # With Nix in the sandbox, the same credential is also bound to the nix
  # binary for github: flake-input tarball fetches: github.com plus its
  # codeload.github.com redirect target. See githubNixProfile below.
  githubNixEnabled = cfg.agent.nix.enable && githubProviderEnabled;

  policySettings = {
    mode = cfg.policy.mode;
    publicRead = cfg.policy.publicRead;
    zones = cleanZones;
    localServices = cfg.policy.localServices;
    extraAllowedRanges = cfg.policy.extraAllowedRanges;
    filesystemReadOnly =
      if cfg.agent.nix.enable then
        lib.filter (p: p != "/nix/store") cfg.policy.filesystemReadOnly
      else
        cfg.policy.filesystemReadOnly;
    filesystemReadWrite = cfg.policy.filesystemReadWrite ++ lib.optional cfg.agent.nix.enable "/nix";
    providers =
      lib.optionalAttrs provider.enable {
        opencode-go = {
          inherit (provider) enable paths;
          inherit (provider) endpoint;
        };
      }
      // lib.optionalAttrs githubProviderEnabled {
        github-mcp = {
          enable = true;
          endpoint = githubEndpoint;
          paths = [ "/**" ];
          protocol = "rest";
          access = "read-write";
        };
      };
    inherit (cfg) mounts;
  };

  # Empty list: the launcher omits --provider, so disabled providers are absent
  # end to end (no profile, no provider create, no attach).
  providerNames =
    lib.optionals provider.enable [ "opencode-go" ]
    ++ lib.optionals githubProviderEnabled [ "github-mcp" ]
    ++ lib.optionals githubNixEnabled [ "github-nix" ];

  agentImage = agentImageFor agentPkgs policySettings providerNames agentExtras;
  allowedIps = policy.allowedIpsFor { inherit (policySettings) extraAllowedRanges localServices; };

  # Bare CLI name gets the nixpkgs binary; an absolute path uses the host's
  # binary, avoiding the nixpkgs-CLI / distro-service mismatch on Arch etc.
  containerCliPkgs =
    if lib.hasPrefix "/" cfg.gateway.containerCli then
      [ ]
    else if cfg.gateway.containerCli == "podman" then
      [ pkgs.podman ]
    else if cfg.gateway.containerCli == "docker" then
      [ pkgs.docker-client ]
    else
      [ ];

  nat64List = lib.concatMapStringsSep ", " (p: ''"${p}"'') cfg.gateway.nat64Prefixes;

  # Provider profile (no secrets): `profile import` puts it in the gateway's
  # store; `provider create` puts the credential there too, from sops files.
  profile = {
    id = "opencode-go";
    display_name = "OpenCode Go";
    description = "OpenCode inference via OPENCODE_API_KEY";
    category = "inference";
    inference_capable = true;
    credentials = [
      (
        {
          name = "api_key";
          description = "OpenCode API key";
          env_vars = [ "OPENCODE_API_KEY" ];
          required = true;
          auth_style = "bearer";
          header_name = "authorization";
        }
        // lib.optionalAttrs (provider.tokenExchange != null) {
          refresh = {
            strategy = "oauth2_client_credentials";
            token_url = provider.tokenExchange.tokenEndpoint;
            material = [
              {
                name = "client_id";
                required = true;
                secret = false;
              }
              {
                name = "client_secret";
                required = true;
                secret = true;
              }
            ];
          };
        }
      )
    ];
    discovery.credentials = [ "api_key" ];
    endpoints =
      map (path: {
        host = provider.endpoint.host;
        port = provider.endpoint.port;
        inherit path;
        protocol = "rest";
        access = "read-write";
        enforcement = cfg.policy.mode;
        allowed_ips = allowedIps;
        allow_encoded_slash = true;
      }) provider.paths
      ++ [
        # OpenCode 2.5.1's Go integration fetches provider config with the
        # same bearer credential; without this endpoint credential-binding
        # denies it as credential_endpoint_mismatch.
        {
          host = provider.endpoint.host;
          port = provider.endpoint.port;
          path = "/console/api/v2/config";
          protocol = "rest";
          access = "read-only";
          enforcement = cfg.policy.mode;
          allowed_ips = allowedIps;
          allow_encoded_slash = true;
        }
      ];
    inherit (provider) binaries;
  };
  profileFile = pkgs.writeText "openshell-opencode-go.json" (builtins.toJSON profile);

  # Same provider mechanism for the GitHub MCP server: inside the sandbox the
  # token is a placeholder env var and the gateway binds the real credential to
  # api.github.com endpoints for the injected server binary.
  githubProfile = {
    id = "github-mcp";
    display_name = "GitHub MCP";
    description = "GitHub API access for the sandboxed GitHub MCP server";
    # v0.1.12 accepts other/inference/agent/source_control/messaging/data/knowledge.
    category = "source_control";
    inference_capable = false;
    credentials = [
      {
        name = "access_token";
        description = "GitHub personal access token";
        env_vars = [ "GITHUB_PERSONAL_ACCESS_TOKEN" ];
        required = true;
        auth_style = "bearer";
        header_name = "authorization";
      }
    ];
    discovery.credentials = [ "access_token" ];
    endpoints = [
      {
        host = githubEndpoint.host;
        port = githubEndpoint.port;
        path = "/**";
        protocol = "rest";
        access = "read-write";
        enforcement = cfg.policy.mode;
        allowed_ips = allowedIps;
        allow_encoded_slash = true;
      }
    ];
    # Only the real MCP server binary may present the placeholder token.
    binaries = [ (lib.getExe flakePkgs.github-mcp-server) ];
  };
  githubProfileFile = pkgs.writeText "openshell-github-mcp.json" (builtins.toJSON githubProfile);

  # Same GitHub credential, different presenter: Nix reads the placeholder
  # from the baked nix.conf `access-tokens` line instead of an env var, and
  # the binding stays read-only and limited to the flake-tarball hosts, so
  # neither the MCP server nor Nix can act as the other.
  githubNixProfile = {
    id = "github-nix";
    display_name = "GitHub Nix";
    description = "GitHub tarball access for Nix flake inputs";
    category = "source_control";
    inference_capable = false;
    credentials = [
      {
        name = "access_token";
        description = "GitHub personal access token";
        env_vars = [ "GITHUB_NIX_PERSONAL_ACCESS_TOKEN" ];
        required = true;
        auth_style = "bearer";
        header_name = "authorization";
      }
    ];
    discovery.credentials = [ "access_token" ];
    # github.com serves /OWNER/REPO/archive/<rev>.tar.gz and 302-redirects to
    # codeload.github.com; both hosts stay bound so the rewrite survives the
    # redirect even when curl does not re-send the Authorization header.
    endpoints = [
      {
        host = "github.com";
        port = 443;
        path = "/**";
        protocol = "rest";
        access = "read-only";
        enforcement = cfg.policy.mode;
        allowed_ips = allowedIps;
        allow_encoded_slash = true;
      }
      {
        host = "codeload.github.com";
        port = 443;
        path = "/**";
        protocol = "rest";
        access = "read-only";
        enforcement = cfg.policy.mode;
        allowed_ips = allowedIps;
        allow_encoded_slash = true;
      }
    ];
    # Only the nix binary may present the placeholder token.
    binaries = [ (lib.getExe agentPkgs.nix) ];
  };
  githubNixProfileFile = pkgs.writeText "openshell-github-nix.json" (builtins.toJSON githubNixProfile);

  # Keep the implicit IPv4-only deny explicit: while IPv6 DNS egress is
  # disabled, an operator-injected IPv6 CIDR must fail the build rather than
  # silently opening v6. lib/policy.nix stays generic for IPv6 consumers.
  gatewayToml =
    assert lib.assertMsg
      (cfg.gateway.ipv6DnsEgress != "disabled" || lib.all (ip: !(lib.hasInfix ":" ip)) allowedIps)
      "openshell-nix: an IPv6 CIDR in policy.extraAllowedRanges or localServices.*.allowedIps requires gateway.ipv6DnsEgress = \"auto\" or \"enabled\"";
    ''
      [openshell]
      version = 2

      [openshell.gateway]
      bind_address = "${cfg.gateway.bindAddress}:${toString cfg.gateway.port}"
      compute_driver = "${cfg.gateway.computeDriver}"
      disable_tls = ${lib.boolToString cfg.gateway.disableTls}
      driver_dir = "${openshell.drivers}/bin"

      [openshell.gateway.auth]
      allow_unauthenticated_users = ${lib.boolToString cfg.gateway.allowUnauthenticatedUsers}

      [openshell.drivers.${cfg.gateway.computeDriver}]
      default_image = "${cfg.gateway.defaultImage}"
      sandbox_runtime_image = "openshell/sandbox:${openshell.version}"
      supervisor_image = "openshell/supervisor:${openshell.version}"
      image_pull_policy = "if_not_present"
      allow_driver_config = ${lib.boolToString (cfg.mounts != [ ])}
      enable_bind_mounts = ${lib.boolToString (cfg.mounts != [ ])}
      policy_dns_ipv6_egress = "${cfg.gateway.ipv6DnsEgress}"
      ${lib.optionalString (cfg.gateway.nat64Prefixes != [ ]) "nat64_prefixes = [ ${nat64List} ]"}
      ${lib.optionalString (cfg.gateway.socketPath != null) ''socket_path = "${cfg.gateway.socketPath}"''}
      ${lib.optionalString (
        cfg.gateway.hostGatewayIp != null
      ) ''host_gateway_ip = "${cfg.gateway.hostGatewayIp}"''}

      ${cfg.gateway.extraConfig}
    '';

  gatewayConfigFile = pkgs.writeText "openshell-gateway.toml" gatewayToml;

  gatewayEnv =
    lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "${k}=${v}") cfg.gateway.environment) + "\n";

  images = [
    {
      name = "openshell/sandbox";
      tag = openshell.version;
      path = openshell.sandboxImage;
    }
    {
      name = "openshell/supervisor";
      tag = openshell.version;
      path = openshell.supervisorImage;
    }
    {
      name = agentImage.imageName;
      tag = agentImage.imageTag;
      path = agentImage.image;
    }
  ];

  providerSpecs =
    lib.optional provider.enable {
      name = "opencode-go";
      profileFile = profileFile;
      # Keep the original marker names so an upgrade does not re-create the
      # already configured opencode-go provider.
      profileMarker = "profile-imported";
      providerMarker = "provider-created";
      secretFile =
        if provider.tokenExchange != null then
          provider.tokenExchange.secretEnvFile
        else
          cfg.credentialEnvFile;
      createArgs =
        if provider.tokenExchange != null then "--runtime-credentials" else "--credential OPENCODE_API_KEY";
      refreshArgs =
        if provider.tokenExchange != null then
          ''
            openshell provider refresh configure opencode-go \
              --credential-key OPENCODE_API_KEY \
              --strategy oauth2-client-credentials \
              --material client_id=${lib.escapeShellArg provider.tokenExchange.clientId} \
              --secret-material-env client_secret=OPENSHELL_CLIENT_SECRET \
              --secret-material-key client_secret
          ''
        else
          "";
    }
    ++ lib.optional githubProviderEnabled {
      name = "github-mcp";
      profileFile = githubProfileFile;
      profileMarker = "profile-imported-github-mcp";
      providerMarker = "provider-created-github-mcp";
      secretFile = cfg.credentialEnvFile;
      createArgs = "--credential GITHUB_PERSONAL_ACCESS_TOKEN";
      refreshArgs = "";
    }
    ++ lib.optional githubNixEnabled {
      name = "github-nix";
      profileFile = githubNixProfileFile;
      profileMarker = "profile-imported-github-nix";
      providerMarker = "provider-created-github-nix";
      secretFile = cfg.credentialEnvFile;
      createArgs = "--credential GITHUB_NIX_PERSONAL_ACCESS_TOKEN";
      createEnv = ''GITHUB_NIX_PERSONAL_ACCESS_TOKEN="$GITHUB_PERSONAL_ACCESS_TOKEN" '';
      refreshArgs = "";
    };

  # Landlock ABI 3 / seccomp notify cannot be checked cheaply
  # from userspace; the real gate is upstream's fail-closed enforcement probe,
  # so a bad kernel shows up at sandbox launch, not here. Upgrade path: read
  # /sys/kernel/security/lsm + probe once upstream exposes one. Read-only: no
  # root actions, no auto-repair. Host glibc needs no check (the gateway links
  # the store glibc); systemd user units are the real host gate.
  preflight = pkgs.writeShellApplication {
    name = "openshell-nix-preflight";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ]
    ++ containerCliPkgs;
    text = ''
      cli=${lib.escapeShellArg cfg.gateway.containerCli}
      driver=${lib.escapeShellArg cfg.gateway.computeDriver}
      user="''${USER:-$(id -un)}"
      failures=()
      warnings=()
      fail() { failures+=("$1"); }

      command -v systemctl >/dev/null 2>&1 || fail "systemctl not found: systemd user units are required"
      command -v "$cli" >/dev/null 2>&1 || fail "container CLI $cli not found: install it or set gateway.containerCli to an absolute path"

      if [[ "$driver" == "podman" ]]; then
        # `podman info` works without the user socket; the gateway's podman
        # system service does not, so require the socket itself.
        systemctl --user is-active podman.socket >/dev/null 2>&1 || \
          fail "rootless Podman socket is not active: systemctl --user enable --now podman.socket"
      elif ! "$cli" info >/dev/null 2>&1 && [[ ! -S /var/run/docker.sock ]]; then
        fail "Docker daemon unreachable: start the daemon or fix /var/run/docker.sock permissions"
      fi

      for f in /etc/subuid /etc/subgid; do
        if [[ ! -r "$f" ]] || ! grep -qw -- "$user" "$f"; then
          fail "$f has no entry for $user: add a subuid/subgid range (usermod --add-subuids/--add-subgids)"
        fi
      done

      cgroupFs="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || true)"
      if [[ "$cgroupFs" != "cgroup2fs" ]]; then
        fail "/sys/fs/cgroup is not cgroup2fs: enable the unified cgroup hierarchy"
      fi

      # sort -V on uname -r is a heuristic for "kernel >= 6.2";
      # vendor kernel suffixes sort as part of the version, good enough here.
      kernel="$(uname -r)"
      oldest="$(printf '%s\n%s\n' "6.2" "$kernel" | sort -V | head -n 1)"
      if [[ "$oldest" != "6.2" ]]; then
        fail "kernel $kernel < 6.2: Landlock ABI 3 needs 6.2+"
      fi

      if command -v loginctl >/dev/null 2>&1; then
        linger="$(loginctl show-user "$user" -p Linger --value 2>/dev/null || true)"
        if [[ "$linger" != "yes" ]]; then
          warnings+=("linger off for $user: loginctl enable-linger $user (only needed for unattended user units)")
        fi
      fi

      if (( ''${#warnings[@]} > 0 )); then
        printf 'openshell-nix-preflight: warning: %s\n' "''${warnings[@]}" >&2
      fi
      if (( ''${#failures[@]} > 0 )); then
        {
          echo "openshell-nix-preflight: host prerequisites missing (systemd + glibc >= 2.28):"
          printf '  - %s\n' "''${failures[@]}"
        } >&2
        exit 1
      fi
      echo "openshell-nix-preflight: OK"
    '';
  };

  # Plaintext gateways must be registered as http://: an https:// registration
  # means mTLS and every CLI call then fails the handshake.
  gatewayUrl = "${
    if cfg.gateway.disableTls then "http" else "https"
  }://${cfg.gateway.bindAddress}:${toString cfg.gateway.port}";

  setupScript = pkgs.writeShellApplication {
    name = "openshell-nix-setup";
    runtimeInputs = [
      openshell.cli
      pkgs.coreutils
      pkgs.jq
      preflight
    ]
    ++ containerCliPkgs;
    text = ''
      openshell-nix-preflight
      cli=${lib.escapeShellArg cfg.gateway.containerCli}
      export XDG_CONFIG_HOME="''${XDG_CONFIG_HOME:-$HOME/.config}"
      export XDG_STATE_HOME="''${XDG_STATE_HOME:-$HOME/.local/state}"
      # Match the gateway unit's %h-based cert dir; a custom XDG_STATE_HOME must
      # not point the CLI at a different TLS directory than the gateway uses.
      export OPENSHELL_LOCAL_TLS_DIR="$HOME/.local/state/openshell/tls"
      stateDir="$XDG_STATE_HOME/openshell-nix"
      mkdir -p "$stateDir"

      ${lib.concatMapStringsSep "\n" (i: ''
        "$cli" image inspect "${i.name}:${i.tag}" >/dev/null 2>&1 || "$cli" load -i "${i.path}"
      '') images}

      # Match the NAME field only: the table's TYPE column reads "local" for
      # every non-remote gateway, which is also the default gateway.name.
      openshell gateway list -o json |
        jq -e --arg n "${cfg.gateway.name}" ${lib.escapeShellArg "any(.[]; .name == $n)"} >/dev/null || \
        openshell gateway add "${gatewayUrl}" --local --name "${cfg.gateway.name}"

      # The exit status alone is not readiness: a gateway that answers but is
      # unhealthy prints Disconnected and still exits 0.
      ready=0
      for _ in $(seq 1 30); do
        if openshell status -o json 2>/dev/null |
          jq -e ${lib.escapeShellArg ".status == \"connected\""} >/dev/null; then
          ready=1
          break
        fi
        sleep 1
      done
      if (( ready == 0 )); then
        openshell status >&2 || true
        echo "openshell-nix: gateway not ready after 30s (see openshell status above)" >&2
        exit 1
      fi

      ${lib.optionalString (providerSpecs != [ ]) ''
        ${lib.concatMapStringsSep "\n" (p: ''
          # Reconcile the imported profile when this flake's generated one changes:
          # profile update needs the live resource_version, so export it and
          # overwrite only the generated fields.
          profileHash="$(sha256sum "${p.profileFile}" | cut -d' ' -f1)"
          if [[ ! -e "$stateDir/${p.profileMarker}" ]]; then
            openshell profile import -f "${p.profileFile}"
            echo "$profileHash" > "$stateDir/${p.profileMarker}"
          elif [[ "$(cat "$stateDir/${p.profileMarker}")" != "$profileHash" ]]; then
            updated="$stateDir/profile-update-${p.name}.json"
            openshell profile export ${p.name} -o json |
              jq --slurpfile generated "${p.profileFile}" '. * $generated[0]' > "$updated"
            openshell profile update ${p.name} -f "$updated"
            rm -f "$updated"
            echo "$profileHash" > "$stateDir/${p.profileMarker}"
          fi
        '') providerSpecs}

        ${lib.concatMapStringsSep "\n" (p: ''
          if [[ ! -e "$stateDir/${p.providerMarker}" ]]; then
            ${lib.optionalString (p.secretFile != null) ''
              if [[ ! -f "${p.secretFile}" ]]; then
                echo "openshell-nix: secret env file ${p.secretFile} is missing" >&2
                exit 1
              fi
              set -a
              # shellcheck disable=SC1091  # sops file exists at activation, not build time
              . "${p.secretFile}"
              set +a
            ''}
            # shellcheck disable=SC2154  # sourced at activation
            ${p.createEnv or ""}openshell provider create --name ${p.name} --type ${p.name} \
              ${p.createArgs} ${lib.concatMapStringsSep " " lib.escapeShellArg cfg.extraProviderCreateArgs}
            ${p.refreshArgs}
            touch "$stateDir/${p.providerMarker}"
          fi
        '') providerSpecs}

        ${lib.optionalString githubNixEnabled ''
          # Older installs stored github-nix under github-mcp's credential env
          # key, which the gateway rejects when both providers attach to a
          # sandbox. Move it to the provider-specific key once.
          if [[ ! -e "$stateDir/provider-migrated-github-nix" ]]; then
            if [[ ! -f "${cfg.credentialEnvFile}" ]]; then
              echo "openshell-nix: secret env file ${cfg.credentialEnvFile} is missing" >&2
              exit 1
            fi
            set -a
            # shellcheck disable=SC1091  # sops file exists at activation, not build time
            . "${cfg.credentialEnvFile}"
            set +a
            # shellcheck disable=SC2154  # sourced at activation
            GITHUB_NIX_PERSONAL_ACCESS_TOKEN="$GITHUB_PERSONAL_ACCESS_TOKEN" \
              openshell provider update github-nix \
                --credential GITHUB_NIX_PERSONAL_ACCESS_TOKEN \
                --credential GITHUB_PERSONAL_ACCESS_TOKEN=
            touch "$stateDir/provider-migrated-github-nix"
          fi
        ''}
      ''}
    '';
  };
in
{
  options.programs.opencode.openshell = {
    enable = lib.mkEnableOption "OpenShell-sandboxed OpenCode (gateway, images, policy, launcher)";

    cliPackage = lib.mkOption {
      type = lib.types.package;
      default = openshell.cli;
      description = "OpenShell CLI built from source.";
    };
    gatewayPackage = lib.mkOption {
      type = lib.types.package;
      default = openshell.gateway;
      description = "OpenShell gateway built from source.";
    };

    agent = {
      extraPackages = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
        description = ''
          Extra packages copied into the agent image (and onto PATH). Use this
          for stdio MCP servers and other tools the sandbox needs.
        '';
      };
      extraBinaries = lib.mkOption {
        type = lib.types.listOf str;
        default = [ ];
        description = ''
          Absolute in-image executable paths to add to the sandbox and provider
          policies. OpenShell matches /proc/<pid>/exe, so name the real binary
          (not a wrapper) of each extra package.
        '';
      };
      nix.enable = lib.mkEnableOption (
        "single-user Nix in the agent image (nix on PATH, /etc/nix/nix.conf with flakes, writable /nix), "
        + "plus built-in read-only zones for github.com, codeload.github.com and cache.nixos.org so flake "
        + "evaluation can fetch locked inputs and substitutes; with mcp.github enabled and a credential "
        + "file, Nix's github.com tarball fetches are authenticated with the same GitHub token"
      );
    };

    mcp.github.enable = lib.mkEnableOption (
      "pre-wired GitHub MCP server (githubMcpAuth in the agent image, a programs.mcp entry, and a github-mcp provider when credentialEnvFile is set)"
    );
    mcp.nix = {
      enable = lib.mkEnableOption (
        "pre-wired Nix MCP server (mcp-nixos in the agent image, a programs.mcp entry, and read-only zones for its API hosts)"
      );
      package = lib.mkOption {
        type = lib.types.package;
        default = mcpNixDefault;
        description = "mcp-nixos package; override to pin a different version. The nixpkgs-unstable default emits an evaluation warning while the upstream fastmcp breakage (nixpkgs#607352) leaves that build broken.";
      };
    };
    mcp.opentofu = {
      enable = lib.mkEnableOption (
        "pre-wired OpenTofu MCP server (opentofu-mcp-server in the agent image, a programs.mcp entry, and a read-only zone for api.opentofu.org)"
      );
      package = lib.mkOption {
        type = lib.types.package;
        default = flakePkgs.opentofu-mcp-server;
        description = "opentofu-mcp-server package; override to pin a different version.";
      };
    };

    gateway = {
      bindAddress = lib.mkOption {
        type = str;
        default = "127.0.0.1";
      };
      port = lib.mkOption {
        type = port;
        default = 17670;
      };
      name = lib.mkOption {
        type = str;
        default = "local";
        description = "Name used with `openshell gateway add --local`; setup matches this exact NAME, not the table's TYPE column.";
      };
      computeDriver = lib.mkOption {
        type = lib.types.enum [
          "podman"
          "docker"
        ];
        default = "podman";
      };
      containerCli = lib.mkOption {
        type = str;
        default = cfg.gateway.computeDriver;
        description = "CLI used to load images at activation. Bare 'podman'/'docker' uses the nixpkgs binary; an absolute path uses the host's binary.";
      };
      socketPath = lib.mkOption {
        type = lib.types.nullOr str;
        default = null;
        description = "socket_path in the driver table (valid for podman and docker).";
      };
      hostGatewayIp = lib.mkOption {
        type = lib.types.nullOr str;
        default = null;
        description = "host_gateway_ip in the driver table (docker: bridge mode only).";
      };
      ipv6DnsEgress = lib.mkOption {
        type = lib.types.enum [
          "disabled"
          "auto"
          "enabled"
        ];
        default = "disabled";
        description = "policy_dns_ipv6_egress in the driver table; 'disabled' gives empty AAAA answers so dual-stack clients fall back to IPv4.";
      };
      nat64Prefixes = lib.mkOption {
        type = lib.types.listOf str;
        default = [ ];
        description = "nat64_prefixes (RFC 6052 /32../96) emitted in the driver table when non-empty; gateway validates at startup.";
      };
      defaultImage = lib.mkOption {
        type = str;
        default = "nvcr.io/nvidia/base/ubuntu:24.04";
      };
      disableTls = lib.mkOption {
        type = bool;
        default = false;
        description = "Run the gateway in plaintext: register it as http:// and skip cert generation.";
      };
      allowUnauthenticatedUsers = lib.mkOption {
        type = bool;
        default = true;
      };
      environment = lib.mkOption {
        type = lib.types.attrsOf str;
        default = {
          OPENSHELL_TELEMETRY_ENABLED = "false";
        };
        description = "Contents of gateway.env (non-secret settings; no credentials here).";
      };
      extraConfig = lib.mkOption {
        type = lib.types.lines;
        default = "";
        description = "Extra TOML appended to gateway.toml.";
      };
    };

    policy = {
      mode = lib.mkOption {
        type = lib.types.enum [
          "enforce"
          "audit"
        ];
        default = "enforce";
        description = "Enforcement on every inspected endpoint. Upstream's YAML default is audit.";
      };
      publicRead = lib.mkOption {
        type = bool;
        default = true;
        description = "Allow GET/HEAD/OPTIONS to public IPv4 unicast on ports 80/443.";
      };
      zones = lib.mkOption {
        type = lib.types.attrsOf zoneType;
        default = { };
        description = ''
          DNS zones merged over the built-in read-only opencode/npm zones.
          Zones are deny-by-default with exceptions unless a zone sets
          default = "allow"; a path-specific exception can permit POST for an
          HTTP MCP endpoint.
        '';
      };
      localServices = lib.mkOption {
        type = lib.types.attrsOf serviceType;
        default = { };
      };
      extraAllowedRanges = lib.mkOption {
        type = lib.types.listOf str;
        default = [ ];
        description = "Extra CIDRs added to the single shared allowed_ips list.";
      };
      filesystemReadOnly = lib.mkOption {
        type = lib.types.listOf str;
        default = [
          "/nix/store"
          "/usr"
          "/lib"
          "/proc"
          "/etc"
        ];
      };
      filesystemReadWrite = lib.mkOption {
        type = lib.types.listOf str;
        default = [
          "/sandbox"
          "/tmp"
          "/dev/null"
        ];
      };
      providers.opencode-go = {
        enable = lib.mkOption {
          type = bool;
          default = true;
          description = "false removes the provider end to end: no policy endpoints, no profile import, no provider create, no launcher --provider.";
        };
        endpoint = {
          host = lib.mkOption {
            type = str;
            default = "opencode.ai";
          };
          port = lib.mkOption {
            type = port;
            default = 443;
          };
        };
        paths = lib.mkOption {
          type = lib.types.listOf str;
          default = policy.presets.opencodeInference.paths;
          description = "Provider endpoint paths (see the note in lib/presets.nix).";
        };
        binaries = lib.mkOption {
          type = lib.types.listOf str;
          default = agent.binaries;
          description = "Real in-image binary paths.";
        };
        tokenExchange = lib.mkOption {
          type = lib.types.nullOr (
            lib.types.submodule {
              options = {
                tokenEndpoint = lib.mkOption {
                  type = str;
                  description = "OAuth2 token endpoint minting the OpenCode key.";
                };
                clientId = lib.mkOption { type = str; };
                secretEnvFile = lib.mkOption {
                  type = str;
                  description = "sops-nix file defining OPENSHELL_CLIENT_SECRET (read at activation, never in the Nix store).";
                };
              };
            }
          );
          default = null;
        };
      };
    };

    mounts = lib.mkOption {
      type = lib.types.listOf mountType;
      default = [ ];
      description = "Opt-in host bind mounts. BYPASSES upload/download isolation: enables allow_driver_config and the driver's enable_bind_mounts.";
    };
    credentialEnvFile = lib.mkOption {
      type = lib.types.nullOr str;
      default = null;
      description = "Any env file defining the provider credentials (OPENCODE_API_KEY; GITHUB_PERSONAL_ACCESS_TOKEN when mcp.github.enable is set), e.g. a sops-nix secret path; sourced at activation only, never in the Nix store or sandbox.";
    };
    extraProviderCreateArgs = lib.mkOption {
      type = lib.types.listOf str;
      default = [ ];
    };
  };

  config = lib.mkIf cfg.enable {
    # Upstream OpenCode-in-OpenShell pattern: seed a Go model so a slow
    # provider-config fetch cannot fall back to a free (policy-denied) model.
    programs.opencode.settings.model = lib.mkDefault "opencode-go/deepseek-v4.1-flash";

    programs.mcp = lib.mkIf (cfg.mcp.github.enable || cfg.mcp.nix.enable || cfg.mcp.opentofu.enable) {
      enable = true;
      servers =
        lib.optionalAttrs cfg.mcp.github.enable {
          github = {
            command = lib.getExe githubMcpAuth;
            args = [ "stdio" ];
          };
        }
        // lib.optionalAttrs cfg.mcp.nix.enable {
          nix = {
            command = lib.getExe cfg.mcp.nix.package;
          };
        }
        // lib.optionalAttrs cfg.mcp.opentofu.enable {
          opentofu = {
            command = lib.getExe cfg.mcp.opentofu.package;
          };
        };
    };

    home.packages = [
      cfg.cliPackage
      agentImage.launcher
      preflight
    ];

    xdg.configFile."openshell/gateway.toml".text = gatewayToml;
    xdg.configFile."openshell/gateway.env".text = gatewayEnv;

    systemd.user.services.openshell-gateway = {
      Unit = {
        Description = "OpenShell Gateway";
      };
      Service = {
        Type = "simple";
        StateDirectory = "openshell/gateway";
        # Upstream preflight rejects a symlinked base config; home-manager's
        # xdg.configFile is always a symlink, so point the service at the store file.
        Environment = [
          "OPENSHELL_LOCAL_TLS_DIR=%h/.local/state/openshell/tls"
          "OPENSHELL_GATEWAY_CONFIG=${gatewayConfigFile}"
        ];
        EnvironmentFile = "-%E/openshell/gateway.env";
        # A plaintext gateway (disableTls) never loads the local TLS dir.
        ExecStartPre = [
          "${cfg.gatewayPackage}/bin/openshell-gateway config preflight"
        ]
        ++ lib.optionals (!cfg.gateway.disableTls) [
          "${cfg.gatewayPackage}/bin/openshell-gateway generate-certs --output-dir \${OPENSHELL_LOCAL_TLS_DIR} --server-san host.openshell.internal"
        ];
        ExecStart = "${cfg.gatewayPackage}/bin/openshell-gateway";
        Restart = "on-failure";
        RestartSec = "5s";
        PrivateTmp = true;
        UMask = "0077";
      };
      Install.WantedBy = [ "default.target" ];
    };

    systemd.user.services.openshell-nix-setup = {
      Unit = {
        Description = "OpenShell flake: load images, register gateway, import profile, create provider";
        After = [ "openshell-gateway.service" ];
        Requires = [ "openshell-gateway.service" ];
      };
      Service = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${setupScript}/bin/openshell-nix-setup";
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
