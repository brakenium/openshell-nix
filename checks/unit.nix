{ nixpkgs, src }:

# Pure-lib unit tests, run by nix-unit from the flake check. Keep these about
# the Nix models; end-to-end policy validity is checked by policy-lint.nix and
# the home-manager assertions by home-manager-eval.nix.
let
  lib = import (nixpkgs + "/lib");
  publicIps = import (src + "/lib/public-ips.nix") { inherit lib; };
  presets = import (src + "/lib/presets.nix") { };
  policy = import (src + "/lib/policy.nix") { inherit lib publicIps presets; };

  mk = args: policy.mkPolicy args;
  endpoints = p: builtins.concatMap (n: n.endpoints) (builtins.attrValues p.network_policies);
  zone = args: (mk args).network_policies."zone-example".endpoints;
in
{
  testPublicIpCount = {
    expr = builtins.length publicIps;
    expected = 103;
  };

  testPublicIpBounds = {
    expr = [
      (builtins.head publicIps)
      (lib.last publicIps)
    ];
    expected = [
      "1.0.0.0/8"
      "208.0.0.0/4"
    ];
  };

  testPublicIpExcludesPrivate = {
    expr = builtins.elem "10.0.0.0/8" publicIps;
    expected = false;
  };

  testDefaultPolicyKeys = {
    expr = builtins.attrNames (mk { }).network_policies;
    expected = [ "public-read" ];
  };

  testDefaultEnforcement = {
    expr = builtins.all (e: e.enforcement == "enforce") (endpoints (mk { }));
    expected = true;
  };

  testSharedAllowedIps = {
    expr =
      let
        eps = endpoints (mk {
          extraAllowedRanges = [ "10.1.0.0/16" ];
          localServices.foo = {
            host = "foo.internal";
            port = 8080;
            allowedIps = [ "10.0.0.0/8" ];
          };
        });
      in
      builtins.all (e: e.allowed_ips == (builtins.head eps).allowed_ips) eps
      && builtins.all (
        e: builtins.elem "10.0.0.0/8" e.allowed_ips && builtins.elem "10.1.0.0/16" e.allowed_ips
      ) eps;
    expected = true;
  };

  testZoneExceptionHost = {
    expr = lib.any (e: e.host == "www.example.com") (zone {
      zones.example = {
        host = "**.example.com";
        exceptions.www = { };
      };
    });
    expected = true;
  };

  testMcpPreset = {
    expr =
      (builtins.head (
        builtins.filter (e: e.protocol == "mcp") (zone {
          zones.example = {
            host = "**.example.com";
            exceptions.api = {
              protocol = "mcp";
            };
          };
        })
      )).rules;
    expected = [
      {
        allow = {
          method = "initialize";
        };
      }
    ];
  };

  testGitPushPreset = {
    expr =
      builtins.length
        (builtins.head (
          builtins.filter (e: (e.path or "") == "/**") (zone {
            zones.example = {
              host = "**.example.com";
              exceptions.git = {
                access = "gitPush";
                path = "/**";
              };
            };
          })
        )).rules;
    expected = 3;
  };

  testProviderEnabled = {
    expr =
      builtins.hasAttr "opencode-inference"
        (mk {
          providers."opencode-go".endpoint.host = "opencode.ai";
        }).network_policies;
    expected = true;
  };

  testProviderCanBeDisabled = {
    expr =
      builtins.hasAttr "opencode-inference"
        (mk {
          providers."opencode-go" = {
            endpoint.host = "opencode.ai";
            enable = false;
          };
        }).network_policies;
    expected = false;
  };

  testGenericProvider = {
    expr =
      let
        p = mk {
          providers."github-mcp" = {
            endpoint.host = "api.github.com";
          };
        };
      in
      builtins.hasAttr "provider-github-mcp" p.network_policies
      && lib.any (e: e.host == "api.github.com") (endpoints p);
    expected = true;
  };

  testNoPublicRead = {
    expr = builtins.hasAttr "public-read" (mk { publicRead = false; }).network_policies;
    expected = false;
  };

  testAuditMode = {
    expr = builtins.all (e: e.enforcement == "audit") (
      endpoints (mk {
        mode = "audit";
      })
    );
    expected = true;
  };

  testInvalidHostRejected = {
    expr =
      (builtins.tryEval (mk {
        zones.bad.host = "foo.**.example.com";
      })).success;
    expected = false;
  };
}
