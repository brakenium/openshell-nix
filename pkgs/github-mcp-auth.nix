{ pkgs }:

# Wrapper for GitHub MCP stdio servers. It handles auth without a token file:
# prefer an injected GITHUB_PERSONAL_ACCESS_TOKEN, otherwise read the gh CLI
# credential store.
pkgs.writeShellApplication {
  name = "github-mcp-server-auth";
  runtimeInputs = [
    pkgs.github-mcp-server
    pkgs.gh
  ];
  text = ''
    if [[ -n "''${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]]; then
      exec github-mcp-server "$@"
    fi
    if token="$(gh auth token --no-refresh 2>/dev/null)" && [[ -n "$token" ]]; then
      export GITHUB_PERSONAL_ACCESS_TOKEN="$token"
      exec github-mcp-server "$@"
    fi
    echo "github-mcp-server-auth: no GitHub credentials available; set GITHUB_PERSONAL_ACCESS_TOKEN or run 'gh auth login'" >&2
    exit 1
  '';
}
