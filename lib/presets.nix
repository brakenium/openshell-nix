_:

# Named endpoint presets. Every fragment is merged by lib/policy.nix, which
# adds `allowed_ips` and `enforcement` to each endpoint.
rec {
  # GET, HEAD, OPTIONS (crates/openshell-supervisor-network/src/opa.rs).
  publicRead = {
    protocol = "rest";
    access = "read-only";
  };

  # Deny-by-default zone: read-only shell so deny_rules are the only gate.
  zoneDeny = {
    protocol = "rest";
    access = "read-only";
    deny_rules = [
      {
        method = "*";
        path = "**";
      }
    ];
  };

  # Fetch only: GET anything, POST the git-upload-pack handshake.
  gitFetch = {
    protocol = "rest";
    rules = [
      {
        allow = {
          method = "GET";
          path = "**";
        };
      }
      {
        allow = {
          method = "POST";
          path = "**/git-upload-pack";
        };
      }
    ];
  };

  # Push is opt-in and separate from gitFetch.
  gitPush = {
    protocol = "rest";
    rules = gitFetch.rules ++ [
      {
        allow = {
          method = "POST";
          path = "**/git-receive-pack";
        };
      }
    ];
  };

  mcp = {
    protocol = "mcp";
    rules = [
      {
        allow = {
          method = "initialize";
        };
      }
    ];
  };

  # Paths taken from static strings in opencode 2.5.0
  # (https://opencode.ai/inference/<vendor>/v1 for inference,
  #  https://opencode.ai/zen/go/v1/usage for usage limits). The old
  # /inference/go/** variant does not occur in that build, so it is dropped.
  # Ceiling: this is not a live sandbox trace; narrow to exact paths once
  # provider traffic is observed in a sandbox, or override `paths` in
  # `providers.opencode-go`.
  opencodeInference = {
    protocol = "rest";
    access = "read-write";
    paths = [
      "/inference/**"
      "/zen/go/**"
    ];
  };
}
