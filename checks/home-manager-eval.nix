{
  pkgs,
  openshell,
  module,
}:

# Evaluate the Home Manager module without adding home-manager as a flake
# input: stub the three HM option namespaces the module writes to. The shipped
# scripts are built here too, so the assertions run against their real text.
let
  inherit (pkgs) lib;
  stubs = { lib, ... }: {
    options = {
      xdg.configFile = lib.mkOption {
        type = lib.types.attrsOf lib.types.attrs;
        default = { };
      };
      systemd.user.services = lib.mkOption {
        type = lib.types.attrsOf lib.types.attrs;
        default = { };
      };
      home.packages = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
      };
      programs.opencode.settings = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
      };
      programs.mcp = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
      };
    };
  };
  evalWith =
    settings:
    lib.evalModules {
      specialArgs = { inherit pkgs; };
      modules = [
        stubs
        module
        {
          programs.opencode.openshell = {
            enable = true;
            policy.localServices.foo = {
              host = "foo.internal";
              port = 8080;
              allowedIps = [ "10.0.0.0/8" ];
            };
          };
        }
        { programs.opencode.openshell = settings; }
      ];
    };
  configFor = settings: (evalWith settings).config;
  tomlFor = settings: (configFor settings).xdg.configFile."openshell/gateway.toml".text;
  succeeds = settings: (lib.tryEval (tomlFor settings)).success;

  ev = evalWith { };
  defaultToml = tomlFor { };
  githubSettings = {
    credentialEnvFile = "/run/secrets/openshell-opencode.env";
    mcp.github.enable = true;
  };
  githubNixSettings = githubSettings // { agent.nix.enable = true; };
  mcpNixSettings = { mcp.nix.enable = true; };
  mcpOpenTofuSettings = { mcp.opentofu.enable = true; };
  mcpBothSettings = {
    mcp.nix.enable = true;
    mcp.opentofu.enable = true;
  };
  dockerToml = tomlFor {
    gateway.computeDriver = "docker";
    mounts = [
      {
        source = "/host";
        target = "/sandbox/host";
      }
    ];
  };

  # The launcher is in home.packages; the setup script is reachable through
  # the unit's ExecStart string.
  launcherFor =
    settings:
    lib.findFirst (p: (p.name or "") == "opencode-openshell") null (configFor settings).home.packages;
  setupFor =
    settings:
    lib.removeSuffix "/bin/openshell-nix-setup" (configFor settings)
    .systemd.user.services.openshell-nix-setup.Service.ExecStart;
  gatewayPreFor =
    settings:
    lib.concatStringsSep " " (
      map toString (configFor settings).systemd.user.services.openshell-gateway.Service.ExecStartPre
    );

  gatewayEnvFor =
    settings: (configFor settings).systemd.user.services.openshell-gateway.Service.Environment;

  checks = {
    gatewayAuthNested = lib.hasInfix "[openshell.gateway.auth]" defaultToml;
    canonicalImagePullPolicy = lib.hasInfix ''image_pull_policy = "if_not_present"'' defaultToml;
    gatewayUsesRegularConfig = lib.any (e: lib.hasPrefix "OPENSHELL_GATEWAY_CONFIG=" e) (
      gatewayEnvFor { }
    );
    ipv6DisabledByDefault = lib.hasInfix ''policy_dns_ipv6_egress = "disabled"'' defaultToml;
    ipv6CidrRejected = !(succeeds { policy.extraAllowedRanges = [ "2001:db8::/32" ]; });
    ipv6EscapeHatch = succeeds {
      gateway.ipv6DnsEgress = "auto";
      policy.extraAllowedRanges = [ "2001:db8::/32" ];
    };
    dockerBindMounts = lib.hasInfix "enable_bind_mounts = true" dockerToml;
    dockerIpv6Disabled = lib.hasInfix ''policy_dns_ipv6_egress = "disabled"'' dockerToml;
    dockerNoPodmanKeys = !(lib.hasInfix "podman" dockerToml);
    tlsGenerateCerts = lib.hasInfix "generate-certs" (gatewayPreFor { });
    plaintextNoGenerateCerts =
      !(lib.hasInfix "generate-certs" (gatewayPreFor {
        gateway.disableTls = true;
      }));
    seededGoModel =
      (configFor { }).programs.opencode.settings.model == "opencode-go/deepseek-v4.1-flash";
    githubMcpDisabled = !(lib.hasAttr "github" ((configFor { }).programs.mcp.servers or { }));
    githubMcpPrograms =
      let
        mcp = (configFor { mcp.github.enable = true; }).programs.mcp;
      in
      mcp.enable
      && lib.hasSuffix "/bin/github-mcp-server-auth" mcp.servers.github.command
      && mcp.servers.github.args == [ "stdio" ];
    mcpNixDisabled = !(lib.hasAttr "nix" ((configFor { }).programs.mcp.servers or { }));
    mcpOpenTofuDisabled = !(lib.hasAttr "opentofu" ((configFor { }).programs.mcp.servers or { }));
    mcpNixPrograms =
      let
        mcp = (configFor mcpNixSettings).programs.mcp;
      in
      mcp.enable
      && lib.hasSuffix "/bin/mcp-nixos" mcp.servers.nix.command
      && (mcp.servers.nix.args or [ ]) == [ ];
    mcpOpenTofuPrograms =
      let
        mcp = (configFor mcpOpenTofuSettings).programs.mcp;
      in
      mcp.enable
      && lib.hasSuffix "/bin/opentofu-mcp-server" mcp.servers.opentofu.command
      && (mcp.servers.opentofu.args or [ ]) == [ ];
    bothMcpPrograms =
      let
        mcp = (configFor mcpBothSettings).programs.mcp;
      in
      mcp.enable
      && lib.hasAttr "nix" mcp.servers
      && lib.hasAttr "opentofu" mcp.servers;
    mcpNixPackageOverride =
      let
        mcp = (configFor {
          mcp.nix.enable = true;
          mcp.nix.package = pkgs.curl;
        }).programs.mcp;
      in
      mcp.servers.nix.command == lib.getExe pkgs.curl;
    mcpOpenTofuPackageOverride =
      let
        mcp = (configFor {
          mcp.opentofu.enable = true;
          mcp.opentofu.package = pkgs.jq;
        }).programs.mcp;
      in
      mcp.servers.opentofu.command == lib.getExe pkgs.jq;
    # The canary-wrapped default still resolves to the same package: lib.warn
    # preserves the value, so the eval-time warning never changes behavior.
    mcpNixDefaultPackage =
      (configFor mcpNixSettings).programs.mcp.servers.nix.command == lib.getExe pkgs.mcp-nixos;
    # Gateway wanted by default.target plus After=default.target on the gateway
    # created a boot ordering cycle with the setup unit (After=gateway).
    gatewayNoAfterDefault =
      !(lib.elem "default.target" (
        (configFor { }).systemd.user.services.openshell-gateway.Unit.After or [ ]
      ));
    setupWantedByDefault =
      lib.elem "default.target"
        (configFor { }).systemd.user.services.openshell-nix-setup.Install.WantedBy;
  };

  result = builtins.toJSON {
    services = builtins.attrNames ev.config.systemd.user.services;
    configFiles = builtins.attrNames ev.config.xdg.configFile;
    packages = map (p: p.name or "?") ev.config.home.packages;
    inherit checks;
  };
in
assert lib.all (x: x) (lib.attrValues checks);
pkgs.runCommand "openshell-nix-hm-eval"
  {
    nativeBuildInputs = [
      pkgs.jq
      openshell.cli
    ];
    launcher = launcherFor { };
    noProviderLauncher = launcherFor { policy.providers.opencode-go.enable = false; };
    setup = setupFor { };
    plaintextSetup = setupFor { gateway.disableTls = true; };
    noProviderSetup = setupFor { policy.providers.opencode-go.enable = false; };
    extraLauncher = launcherFor {
      agent.extraPackages = [ pkgs.curl ];
      agent.extraBinaries = [ "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-extra-mcp/bin/extra-mcp" ];
    };
    extraSetup = setupFor {
      agent.extraBinaries = [ "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-extra-mcp/bin/extra-mcp" ];
    };
    nixLauncher = launcherFor { agent.nix.enable = true; };
    githubLauncher = launcherFor githubSettings;
    githubNoCredLauncher = launcherFor { mcp.github.enable = true; };
    githubNixLauncher = launcherFor githubNixSettings;
    githubNixNoCredLauncher = launcherFor {
      agent.nix.enable = true;
      mcp.github.enable = true;
    };
    githubSetup = setupFor githubSettings;
    githubNixSetup = setupFor githubNixSettings;
    mcpNixLauncher = launcherFor mcpNixSettings;
    mcpOpenTofuLauncher = launcherFor mcpOpenTofuSettings;
    bothMcpLauncher = launcherFor mcpBothSettings;
    mcpNixOverrideLauncher = launcherFor {
      mcp.nix.enable = true;
      mcp.nix.package = pkgs.curl;
    };
    mcpOpenTofuOverrideLauncher = launcherFor {
      mcp.opentofu.enable = true;
      mcp.opentofu.package = pkgs.jq;
    };
    resultFile = pkgs.writeText "openshell-nix-hm-eval.json" result;
  }
  ''
    # The launcher must detach (no surprise scratch shell) and attach the
    # provider only when the provider is enabled.
    grep -q -- '--detach' "$launcher/bin/opencode-openshell"
    grep -q -- '--provider "opencode-go"' "$launcher/bin/opencode-openshell"
    ! grep -q -- '--provider' "$noProviderLauncher/bin/opencode-openshell"

    # The registered scheme follows disableTls; registration checks the NAME
    # field via structured output, not the TYPE column of the table.
    grep -q 'https://127.0.0.1:17670' "$setup/bin/openshell-nix-setup"
    ! grep -q 'http://127.0.0.1:17670' "$setup/bin/openshell-nix-setup"
    grep -q -- 'gateway list -o json' "$setup/bin/openshell-nix-setup"
    grep -q 'http://127.0.0.1:17670' "$plaintextSetup/bin/openshell-nix-setup"
    ! grep -q 'https://127.0.0.1:17670' "$plaintextSetup/bin/openshell-nix-setup"

    # Provider setup disappears with the provider, not just its policy endpoints.
    grep -q 'profile import' "$setup/bin/openshell-nix-setup"
    grep -q 'provider create' "$setup/bin/openshell-nix-setup"
    ! grep -q 'profile import' "$noProviderSetup/bin/openshell-nix-setup"
    ! grep -q 'provider create' "$noProviderSetup/bin/openshell-nix-setup"

    # Launcher runs in the uploaded project, dereferences HM config symlinks,
    # and suppresses opencode's own model/plugin network probes.
    grep -q -- '--workdir "/sandbox/$projectName"' "$launcher/bin/opencode-openshell"
    grep -q -- 'cp -rL' "$launcher/bin/opencode-openshell"
    grep -q -- 'sandbox upload "$name" "$stage/opencode" /sandbox/.config' "$launcher/bin/opencode-openshell"
    grep -q -- 'OPENCODE_DISABLE_MODELS_FETCH=1' "$launcher/bin/opencode-openshell"

    # Sessions are kept per project across disposable sandboxes: upload the
    # host store, stop the in-sandbox server, then download it back.
    grep -q -- '--env XDG_DATA_HOME=/sandbox/.local/share' "$launcher/bin/opencode-openshell"
    grep -q -- 'openshell-nix/sessions/$projectKey' "$launcher/bin/opencode-openshell"
    grep -q -- 'flock 9' "$launcher/bin/opencode-openshell"
    grep -q -- 'service stop' "$launcher/bin/opencode-openshell"
    grep -q -- 'sandbox upload "$name" "$sessionStore" /sandbox/.local/share' "$launcher/bin/opencode-openshell"
    grep -q -- 'sandbox download "$name" "/sandbox/.local/share/opencode"' "$launcher/bin/opencode-openshell"

    # A changed generated profile is reconciled against the live gateway one.
    grep -q -- 'profile update' "$setup/bin/openshell-nix-setup"
    grep -q -- 'sha256sum' "$setup/bin/openshell-nix-setup"

    # Consumer-supplied packages/binaries flow into the image tag, sandbox
    # policy, and generated provider profile (generic extension point).
    extraPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$extraLauncher/bin/opencode-openshell" | head -1)"
    grep -q -- 'extra-mcp/bin/extra-mcp' "$extraPolicy"
    extraProfile="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-go.json' "$extraSetup/bin/openshell-nix-setup" | head -1)"
    grep -q -- 'extra-mcp/bin/extra-mcp' "$extraProfile"
    test "$(grep -o -- '--from "[^"]*"' "$launcher/bin/opencode-openshell")" != "$(grep -o -- '--from "[^"]*"' "$extraLauncher/bin/opencode-openshell")"

    # Nix is opt-in: it adds the binary to the image/policy, makes /nix
    # read-write instead of /nix/store read-only, changes the image tag, and
    # opens read-only zones for flake tarballs and substitutes.
    defaultPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$launcher/bin/opencode-openshell" | head -1)"
    nixPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$nixLauncher/bin/opencode-openshell" | head -1)"
    grep -q '"/nix/store"' "$defaultPolicy"
    ! grep -q -- '${pkgs.nix}/bin/nix' "$defaultPolicy"
    grep -q '"/nix"' "$nixPolicy"
    ! grep -q '"/nix/store"' "$nixPolicy"
    grep -q -- '${pkgs.nix}/bin/nix' "$nixPolicy"
    grep -q 'github.com' "$nixPolicy"
    grep -q 'codeload.github.com' "$nixPolicy"
    grep -q 'cache.nixos.org' "$nixPolicy"
    ! grep -q 'github.com' "$defaultPolicy"
    ! grep -q 'codeload.github.com' "$defaultPolicy"
    ! grep -q 'cache.nixos.org' "$defaultPolicy"
    test "$(grep -o -- '--from "[^"]*"' "$launcher/bin/opencode-openshell")" != "$(grep -o -- '--from "[^"]*"' "$nixLauncher/bin/opencode-openshell")"

    # mcp.github pre-wires the auth wrapper, the real server binary, and (with
    # a credential file) the github-mcp provider profile, policy and attachment.
    githubPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$githubLauncher/bin/opencode-openshell" | head -1)"
    grep -Eq 'github-mcp-server[^/]*/bin/github-mcp-server' "$githubPolicy"
    grep -q 'api.github.com' "$githubPolicy"
    grep -q -- '--provider "opencode-go"' "$githubLauncher/bin/opencode-openshell"
    grep -q -- '--provider "github-mcp"' "$githubLauncher/bin/opencode-openshell"
    ! grep -q -- '--provider "github-mcp"' "$githubNoCredLauncher/bin/opencode-openshell"
    grep -q -- '--credential GITHUB_PERSONAL_ACCESS_TOKEN' "$githubSetup/bin/openshell-nix-setup"
    grep -q 'profile-imported-github-mcp' "$githubSetup/bin/openshell-nix-setup"
    githubProfile="$(grep -o '/nix/store/[a-z0-9]*-openshell-github-mcp.json' "$githubSetup/bin/openshell-nix-setup" | head -1)"
    grep -q 'GITHUB_PERSONAL_ACCESS_TOKEN' "$githubProfile"
    grep -q 'api.github.com' "$githubProfile"

    # With Nix enabled too, the same GitHub credential is bound to the nix
    # binary alone, read-only, on the flake-tarball hosts; no Nix or no
    # credential file means no github-nix provider at all.
    grep -q -- '--provider "github-nix"' "$githubNixLauncher/bin/opencode-openshell"
    ! grep -q -- '--provider "github-nix"' "$githubLauncher/bin/opencode-openshell"
    ! grep -q -- '--provider "github-nix"' "$githubNixNoCredLauncher/bin/opencode-openshell"
    ! grep -q -- '--provider "github-nix"' "$nixLauncher/bin/opencode-openshell"
    grep -q 'profile-imported-github-nix' "$githubNixSetup/bin/openshell-nix-setup"
    grep -q -- '--credential GITHUB_NIX_PERSONAL_ACCESS_TOKEN' "$githubNixSetup/bin/openshell-nix-setup"
    grep -q 'provider-migrated-github-nix' "$githubNixSetup/bin/openshell-nix-setup"
    githubNixProfile="$(grep -o '/nix/store/[a-z0-9]*-openshell-github-nix.json' "$githubNixSetup/bin/openshell-nix-setup" | head -1)"
    grep -q 'GITHUB_NIX_PERSONAL_ACCESS_TOKEN' "$githubNixProfile"
    ! grep -q 'GITHUB_PERSONAL_ACCESS_TOKEN' "$githubNixProfile"
    grep -q '"access":"read-only"' "$githubNixProfile"
    grep -q 'github.com' "$githubNixProfile"
    grep -q 'codeload.github.com' "$githubNixProfile"
    grep -q -- '${pkgs.nix}/bin/nix' "$githubNixProfile"
    ! grep -q 'github-mcp-server' "$githubNixProfile"

    # mcp.nix / mcp.opentofu add their binary, fixed read-only zones (plus
    # the cache.nixos.org zone shared with agent.nix.enable and the
    # search.nixos.org backend write exception), and package override
    # independently; OpenTofu egress is not tied to agent.nix.enable and
    # neither leaks into the other's policy.
    mcpNixPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$mcpNixLauncher/bin/opencode-openshell" | head -1)"
    grep -Eq 'mcp-nixos[^/]*/bin/mcp-nixos' "$mcpNixPolicy"
    for host in \
      search.nixos.org \
      nix-community.github.io \
      nix-darwin.github.io \
      api.flakehub.com \
      nvf.notashelf.dev \
      wiki.nixos.org \
      nix.dev \
      noogle.dev \
      search.devbox.sh; do
      grep -q "$host" "$mcpNixPolicy"
    done
    ! grep -q 'api.opentofu.org' "$mcpNixPolicy"
    # Shared with agent.nix.enable, and the search backend carries a write
    # exception for mcp-nixos's Elasticsearch POSTs.
    grep -q 'cache.nixos.org' "$mcpNixPolicy"
    grep -Fq '/backend/**' "$mcpNixPolicy"
    ! grep -q 'search.nixos.org' "$defaultPolicy"
    ! grep -q 'api.opentofu.org' "$defaultPolicy"
    ! grep -q 'search.nixos.org' "$nixPolicy"
    ! grep -q 'api.opentofu.org' "$nixPolicy"
    test "$(grep -o -- '--from "[^"]*"' "$launcher/bin/opencode-openshell")" != "$(grep -o -- '--from "[^"]*"' "$mcpNixLauncher/bin/opencode-openshell")"

    mcpOpenTofuPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$mcpOpenTofuLauncher/bin/opencode-openshell" | head -1)"
    grep -Eq 'opentofu-mcp-server[^/]*/bin/opentofu-mcp-server' "$mcpOpenTofuPolicy"
    grep -q 'api.opentofu.org' "$mcpOpenTofuPolicy"
    ! grep -q 'search.nixos.org' "$mcpOpenTofuPolicy"
    ! grep -q 'cache.nixos.org' "$mcpOpenTofuPolicy"
    test "$(grep -o -- '--from "[^"]*"' "$launcher/bin/opencode-openshell")" != "$(grep -o -- '--from "[^"]*"' "$mcpOpenTofuLauncher/bin/opencode-openshell")"

    bothMcpPolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$bothMcpLauncher/bin/opencode-openshell" | head -1)"
    grep -q 'search.nixos.org' "$bothMcpPolicy"
    grep -q 'api.opentofu.org' "$bothMcpPolicy"

    mcpNixOverridePolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$mcpNixOverrideLauncher/bin/opencode-openshell" | head -1)"
    grep -q '${pkgs.curl}/bin/curl' "$mcpNixOverridePolicy"
    ! grep -Eq 'mcp-nixos[^/]*/bin/mcp-nixos' "$mcpNixOverridePolicy"
    mcpOpenTofuOverridePolicy="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-policy.yaml' "$mcpOpenTofuOverrideLauncher/bin/opencode-openshell" | head -1)"
    grep -q '${pkgs.jq}/bin/jq' "$mcpOpenTofuOverridePolicy"
    ! grep -Eq 'opentofu-mcp-server[^/]*/bin/opentofu-mcp-server' "$mcpOpenTofuOverridePolicy"

    # Every generated provider profile must use a category the pinned CLI
    # accepts. `openshell provider profile lint -f` needs a live gateway, so
    # check categories against the CLI's own source instead.
    goProfile="$(grep -o '/nix/store/[a-z0-9]*-openshell-opencode-go.json' "$setup/bin/openshell-nix-setup" | head -1)"
    categoriesFile="$TMPDIR/openshell-categories"
    sed -n '/fn provider_profile_category_to_yaml/,/^}/p' \
      ${openshell.src}/crates/openshell-providers/src/profiles.rs \
      | grep -o '=> "[a-z_]*"' | cut -d'"' -f2 | sort -u > "$categoriesFile"
    for profile in "$goProfile" "$githubProfile" "$githubNixProfile"; do
      category="$(jq -r '.category' "$profile")"
      grep -Fxq "$category" "$categoriesFile"
    done

    # Lint the actual HM-generated policies for both disabled and enabled
    # permutations of the new MCP zones.
    export HOME="$TMPDIR" XDG_CONFIG_HOME="$TMPDIR"
    for p in \
      "$defaultPolicy" \
      "$nixPolicy" \
      "$mcpNixPolicy" \
      "$mcpOpenTofuPolicy" \
      "$bothMcpPolicy"; do
      openshell policy lint "$p"
    done

    cp "$resultFile" "$out"
  ''
