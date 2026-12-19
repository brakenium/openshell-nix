{ pkgs }:

# Wrapper for GitHub MCP stdio servers. Auth comes solely from the injected
# GITHUB_PERSONAL_ACCESS_TOKEN (the OpenShell provider placeholder; the gateway
# binds the real token to api.github.com).
pkgs.writeShellApplication {
  name = "github-mcp-server-auth";
  runtimeInputs = [ pkgs.github-mcp-server ];
  text = ''
    if [[ -z "''${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]]; then
      echo "github-mcp-server-auth: GITHUB_PERSONAL_ACCESS_TOKEN is not set" >&2
      exit 1
    fi
    exec github-mcp-server "$@"
  '';
}
