{
  pkgs,
  openshell,
  policy,
}:

# Every generated policy shape goes through the real offline linter.
let
  inherit (pkgs) lib;
  cases = {
    default = { };
    audit = {
      mode = "audit";
    };
    noPublicRead = {
      publicRead = false;
    };
    zones = {
      binaries = [
        "/usr/bin/opencode"
        "/usr/bin/git"
        "/usr/bin/gh"
      ];
      zones = {
        example = {
          host = "**.example.com";
          exceptions = {
            www = {
              access = "read-only";
            };
            git = {
              gitFetch = true;
              path = "/**/git";
            };
            mcp = {
              protocol = "mcp";
              path = "/mcp";
            };
          };
        };
        exact = {
          host = "api.example.org";
          default = "deny";
          exceptions.api = {
            access = "read-write";
            path = "/v1/**";
          };
        };
      };
      localServices.foo = {
        host = "foo.internal";
        port = 8080;
        allowedIps = [ "10.0.0.0/8" ];
        access = "read-write";
      };
      extraAllowedRanges = [ "10.1.0.0/16" ];
    };
    provider = {
      binaries = [ "/usr/bin/opencode" ];
      providers."opencode-go" = {
        endpoint = {
          host = "opencode.ai";
          port = 443;
        };
      };
      providers."github-mcp" = {
        endpoint = {
          host = "api.github.com";
          port = 443;
        };
        paths = [ "/**" ];
        protocol = "rest";
        access = "read-write";
      };
    };
    push = {
      zones.example = {
        host = "**.example.com";
        exceptions.git = {
          access = "gitPush";
          path = "/**";
        };
      };
    };
  };
  files = lib.mapAttrsToList (name: cfg: {
    name = "${name}.yaml";
    path = pkgs.writeText "openshell-nix-policy-${name}.yaml" (policy.toYAML (policy.mkPolicy cfg));
  }) cases;
  dir = pkgs.linkFarm "openshell-nix-policies" files;
in
pkgs.runCommand "openshell-nix-policy-lint"
  {
    nativeBuildInputs = [ openshell.cli ];
  }
  ''
    export HOME="$TMPDIR" XDG_CONFIG_HOME="$TMPDIR"
    for f in ${dir}/*.yaml; do
      echo "linting $f"
      openshell policy lint "$f"
    done
    touch "$out"
  ''
