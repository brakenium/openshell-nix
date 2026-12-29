{
  description = "NVIDIA OpenShell v0.1.12 built from source, with sandboxed agent config";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs systems;
      pkgsFor = system: import nixpkgs { inherit system; };

      publicIps = import ./lib/public-ips.nix { inherit lib; };
      presets = import ./lib/presets.nix { };
      policy = (import ./lib/policy.nix { inherit lib publicIps presets; }) // {
        inherit publicIps presets;
      };

      openshellFor = pkgs: import ./pkgs/openshell.nix { inherit pkgs; };
      githubMcpAuthFor = pkgs: import ./pkgs/github-mcp-auth.nix { inherit pkgs; };
      agentFor = pkgs: extras: import ./agents/opencode.nix ({ inherit pkgs; } // extras);
      agentImageFor =
        pkgs: settings: providerNames: extras:
        import ./pkgs/agent-image.nix {
          inherit
            pkgs
            policy
            settings
            providerNames
            ;
          openshell = openshellFor pkgs;
          agent = agentFor pkgs extras;
        };

      packagesFor =
        pkgs:
        let
          o = openshellFor pkgs;
          a = agentImageFor pkgs { } [ "opencode-go" ] { };
        in
        {
          default = o.cli;
          openshell = o.cli;
          openshell-gateway = o.gateway;
          openshell-driver-podman = o.driverPodman;
          openshell-driver-docker = o.driverDocker;
          openshell-drivers = o.drivers;
          openshell-supervisor = o.supervisor;
          openshell-sandbox = o.sandbox;
          sandbox-image = o.sandboxImage;
          supervisor-image = o.supervisorImage;
          agent-image = a.image;
          opencode-openshell = a.launcher;
          github-mcp-server-auth = githubMcpAuthFor pkgs;
        };
    in
    {
      lib = { inherit publicIps presets policy; };

      # Use `prev` so the overlay does not recurse through pkgs.openshell.
      overlays.default = _: prev: {
        openshell-nix =
          let
            o = openshellFor prev;
          in
          {
            inherit (o)
              cli
              gateway
              driverPodman
              driverDocker
              supervisor
              sandbox
              drivers
              sandboxImage
              supervisorImage
              ;
            githubMcpAuth = githubMcpAuthFor prev;
          };
      };

      packages = forAllSystems (system: packagesFor (pkgsFor system));

      homeManagerModules.default = import ./modules/home-manager.nix {
        inherit
          openshellFor
          githubMcpAuthFor
          agentFor
          agentImageFor
          policy
          pkgsFor
          ;
      };

      nixosModules.default = ./modules/nixos.nix;

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            packages = [
              (openshellFor pkgs).cli
              pkgs.statix
              pkgs.deadnix
              pkgs.nixfmt
              pkgs.nix-unit
            ];
          };
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-tree);

      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          o = openshellFor pkgs;
          p = packagesFor pkgs;
        in
        {
          policy-lint = import ./checks/policy-lint.nix {
            inherit pkgs policy;
            openshell = o;
          };
          public-ips =
            pkgs.runCommand "openshell-nix-public-ips"
              {
                nativeBuildInputs = [ pkgs.python3 ];
                ipsJSON = builtins.toJSON publicIps;
                passAsFile = [ "ipsJSON" ];
              }
              ''
                python3 ${./checks/public-ips.py} "$ipsJSONPath" > "$out"
              '';
          home-manager-eval = import ./checks/home-manager-eval.nix {
            inherit pkgs;
            openshell = o;
            module = self.homeManagerModules.default;
          };

          # Nix linters run against the whole flake source; both fail on findings.
          statix =
            pkgs.runCommand "openshell-nix-statix"
              {
                nativeBuildInputs = [ pkgs.statix ];
              }
              ''
                cd ${self}
                statix check .
                touch "$out"
              '';
          deadnix =
            pkgs.runCommand "openshell-nix-deadnix"
              {
                nativeBuildInputs = [ pkgs.deadnix ];
              }
              ''
                cd ${self}
                deadnix --fail .
                touch "$out"
              '';
          formatting =
            pkgs.runCommand "openshell-nix-formatting"
              {
                nativeBuildInputs = [ pkgs.nixfmt ];
              }
              ''
                cd ${self}
                nixfmt --check $(find . -name '*.nix' -type f -not -path './result*' | sort)
                touch "$out"
              '';
          unit =
            pkgs.runCommand "openshell-nix-unit"
              {
                nativeBuildInputs = [ pkgs.nix-unit ];
              }
              ''
                export HOME="$(realpath .)"
                nix-unit --quiet --eval-store "$HOME" \
                  --arg nixpkgs "${nixpkgs}" --arg src "${self}" \
                  ${./checks/unit.nix}
                touch "$out"
              '';

          # Package builds (the Rust -p builds share one vendored cargoHash).
          cli = p.openshell;
          gateway = p.openshell-gateway;
          supervisor = p.openshell-supervisor;
          sandbox = p.openshell-sandbox;
          drivers = p.openshell-drivers;
          inherit (p) agent-image;
          # The nix-enabled image exercises the customization layer that sets
          # up /nix (where the build-time chown used to fail).
          nix-agent-image = (agentImageFor pkgs { } [ "opencode-go" ] { nix = true; }).image;
          # The access-token placeholder must reach the baked nix.conf and
          # rotate the image tag; grepping the config file needs no image
          # build.
          github-nix-conf =
            let
              nixAgent = agentImageFor pkgs { } [ "opencode-go" ] { nix = true; };
              githubNixAgent =
                agentImageFor pkgs { } [ "opencode-go" ]
                  {
                    nix = true;
                    nixAccessTokens = [ "github.com=openshell:resolve:env:GITHUB_NIX_PERSONAL_ACCESS_TOKEN" ];
                  };
            in
            pkgs.runCommand "openshell-nix-github-nix-conf"
              {
                conf = githubNixAgent.nixConf;
                plainConf = nixAgent.nixConf;
              }
              ''
                grep -q 'access-tokens = github.com=openshell:resolve:env:GITHUB_NIX_PERSONAL_ACCESS_TOKEN' "$conf"
                ! grep -q 'access-tokens' "$plainConf"
                test "${nixAgent.imageTag}" != "${githubNixAgent.imageTag}"
                touch "$out"
              '';
          inherit (p) sandbox-image;
          inherit (p) supervisor-image;
        }
      );

      # CI matrix: every check on x86_64, only the two image builds on aarch64
      # (the other checks are architecture-independent).
      ciChecks = {
        x86_64-linux = self.checks.x86_64-linux;
        aarch64-linux = {
          inherit (self.checks.aarch64-linux) sandbox-image supervisor-image;
        };
      };
    };
}
