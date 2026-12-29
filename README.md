# openshell-nix

Reusable, open-source Nix flake that builds [NVIDIA OpenShell](https://github.com/ai-openshell/openshell)
**v0.1.12 from source** and gives you sandboxed, Home Manager-style agent config
(`programs.<name>.openshell.*`, currently `programs.opencode.openshell`).

Hosted at `github.com/<owner>/openshell-nix`. No host-specific domains, credentials,
issuers or secrets live in this repo: those belong to the consuming `nixconfig`.

Licensed GPL-3.0 (see [LICENSE](LICENSE)).

## What it does

- Builds the OpenShell CLI, gateway, Podman/Docker drivers, supervisor and static
  sandbox binary as separate `buildRustPackage` `-p` builds from the v0.1.12
  source tarball (plus an override of nixpkgs' `openshell` for the CLI). No
  prebuilt NVIDIA release binaries are ever used.
- Builds the sandbox and supervisor runtime images with `dockerTools`, and an
  agent image on top of `nvcr.io/nvidia/base/ubuntu:24.04` containing opencode,
  git, gh, rtk, CA certs, and their real `/nix/store/...` binary paths;
  consumers can add their own packages and binaries through HM options.
- Generates an OpenShell sandbox policy (deny-by-default DNS zones with
  built-in read-only allowances for `models.opencode.ai` and
  `registry.npmjs.org`, one
  shared `allowed_ips` list, `allow_encoded_slash` on every endpoint for npm
  scoped packages, `enforce` on every inspected endpoint) and lints every
  generated policy with the offline `openshell policy lint` in flake checks.
- Home Manager module (all Nix-store-managed parts): copies the upstream user
  systemd unit with preflight and cert generation, writes `gateway.toml`/
  `gateway.env`, loads images with the configured container CLI on activation,
  registers the local gateway, imports the provider profile and reconciles it
  when the generated one changes, and creates the
  provider once with the credential fed from an env file (secrets go to the
  gateway's encrypted store, never the Nix store). CLI + launcher and a
  read-only `openshell-nix-preflight` go on `PATH`; the policy YAML is baked
  into the launcher. IPv6 DNS egress is disabled by default.
- Optional pre-wired GitHub MCP: `programs.opencode.openshell.mcp.github.enable = true`
  adds `githubMcpAuth` and the real `github-mcp-server` binary to the agent
  image/policy, registers the server in `programs.mcp.servers.github`, and
  (when `credentialEnvFile` is set) wires a `github-mcp` OpenShell provider so
  the token is bound by the gateway rather than exposed in the sandbox.
- Optional pre-wired Nix MCP: `programs.opencode.openshell.mcp.nix.enable = true`
  adds `mcp-nixos` to the agent image/policy, registers it in
  `programs.mcp.servers.nix`, and opens read-only zones for its API hosts
  (`search.nixos.org`, `nix-community.github.io`, `nix-darwin.github.io`,
  `api.flakehub.com`, `nvf.notashelf.dev`, `wiki.nixos.org`, `nix.dev`,
  `noogle.dev`, `search.devbox.sh`, plus `cache.nixos.org`, shared with
  `agent.nix.enable`, for the NixHub binary-cache status tool). The
  `search.nixos.org` zone carries a write exception for `/backend/**`:
  stats and flake search POST to Elasticsearch `/_search`/`/_count`.
  No credentials are needed; override `mcp.nix.package` to pin another
  build — the nixpkgs-unstable default emits an evaluation warning while
  the upstream fastmcp breakage (nixpkgs#607352) leaves it unreliable.
- Optional pre-wired OpenTofu MCP: `programs.opencode.openshell.mcp.opentofu.enable = true`
  adds `opentofu-mcp-server` to the agent image/policy, registers it in
  `programs.mcp.servers.opentofu`, and opens a read-only zone for
  `api.opentofu.org`. No credentials are needed; override
  `mcp.opentofu.package` to pin another build.
- NixOS module (optional, root-only): Podman (rootless by default) or Docker,
  subuid/subgid ranges, `loginctl enable-linger`.

## Quick start

Add the flake input (replace `<owner>`):

```nix
inputs.openshell-nix.url = "github:<owner>/openshell-nix";
```

Home Manager side (inside the user's HM config):

```nix
{
  imports = [ inputs.openshell-nix.homeManagerModules.default ];
  programs.opencode.openshell = {
    enable = true;
    # any env file with the enabled providers' credentials, read at activation only:
    credentialEnvFile = config.sops.secrets."openshell-opencode".path;
  };
}
```

Then run `home-manager switch` and `opencode-openshell` from a project directory.
`systemd.user.startServices` defaults to `true`, so the two user units start on
any systemd distro; `EnvironmentFile=-%E/openshell/gateway.env` matches
upstream's own .deb unit (`%E` = `~/.config`). The launcher uploads the project
to `/sandbox/<basename>`, runs opencode there, and downloads that directory back
on exit. It also uploads a dereferenced copy of `~/.config/opencode` to
`/sandbox/.config/opencode`, so `programs.opencode.settings` (HM's normal
options) is the place for opencode config; this flake adds no settings options of
its own; the module seeds `opencode-go/deepseek-v4.1-flash` as the default
model (overridable via `programs.opencode.settings.model`).

OpenCode sessions are kept per project across sandbox runs in
`${XDG_STATE_HOME:-~/.local/state}/openshell-nix/sessions/<sha256(project path)>/opencode`
(SQLite DB, WAL, and shell outputs). The launcher uploads this store before
running OpenCode and, after stopping the in-sandbox background service so the
WAL is checkpointed, downloads and atomically swaps it back on exit. A lock
serializes concurrent runs for the same project; if project or session download
fails, the sandbox is kept for recovery. This store is separate from the host's
own `~/.local/share/opencode`; use `opencode session export`/`import` to move
sessions into a host OpenCode instance.
`OPENSHELL_NIX_PROJECT` overrides the project path,
`OPENSHELL_NIX_KEEP=1` keeps the sandbox for debugging.

Telemetry is off by default (`OPENSHELL_TELEMETRY_ENABLED=false`); the gateway
listens on `127.0.0.1:17670` with local mTLS certs generated at activation.

## Home Manager only (Arch / other distros)

`homeManagerModules.default` owns 100% of the Nix-store-managed parts — no
`nixosModules` import needed. Scope: `systemd + glibc >= 2.28` hosts (Arch,
Debian 12+, Ubuntu 22.04+, Fedora, RHEL 8+/Rocky 8+). The gateway links the
*store* glibc, so host glibc is not a technical gate; systemd user units are.
Do the root/host prerequisites once by hand (Podman 5.x or Docker 28+, user
socket, subuid/subgid, linger, cgroups v2, kernel 6.2+ with Landlock ABI 3 and
seccomp notify):

```sh
sudo pacman -S podman                         # or apt/dnf install podman / docker
systemctl --user enable --now podman.socket  # docker: sudo systemctl enable --now docker.socket
sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$USER"
# or add "$USER:100000:65536" to both /etc/subuid and /etc/subgid
sudo loginctl enable-linger "$USER"           # only for unattended user units
```

On older kernels add `systemd.unified_cgroup_hierarchy=1` to the boot args for
cgroups v2. Then:

```sh
home-manager switch
openshell-nix-preflight   # read-only, no root actions; aggregates all failures
opencode-openshell        # in a scratch repo
```

`openshell-nix-preflight` also runs as the first command of the
`openshell-nix-setup` unit (`journalctl --user -u openshell-nix-setup`). It
checks `systemctl`/container CLI availability, the engine socket, `/etc/subuid`
+ `/etc/subgid`, cgroups v2, kernel >= 6.2, and warns (not fails) when linger is
off. It performs no auto-repair.

For a distro podman service with a nixpkgs CLI mismatch, set
`gateway.containerCli = "/usr/bin/podman"` (absolute path = host binary); the
default bare name (`gateway.computeDriver`) adds the nixpkgs binary to the
setup service's `PATH`.

### NixOS minimal config (optional)

Only needed for the four root settings HM cannot do; skip it on Arch:

```nix
{
  imports = [ inputs.openshell-nix.nixosModules.default ];
  services.openshell-nix = { enable = true; driver = "podman"; user = "alice"; linger = true; };
}
```

## Policy model

`programs.opencode.openshell.policy.*`:

| Option | Default | Meaning |
| --- | --- | --- |
| `mode` | `enforce` | `enforce`/`audit` on **every** endpoint. Upstream YAML defaults to `audit` (a trap). |
| `publicRead` | `true` | GET/HEAD/OPTIONS to public IPv4 unicast on ports 80/443. |
| `zones.<n>.host` | — | DNS glob, ≥3 labels, `**` only as the whole first label (e.g. `**.example.com`). |
| `zones.<n>.default` | `deny` | `deny` = read-only preset plus `deny_rules: [{method:"*", path:"**"}]`. |
| `zones.<n>.exceptions.<e>` | — | `{host, port, path, protocol, access}`; host defaults to zone host with `**` replaced by `<e>`. |
| `exceptions.<e>.access` | `read-only` | `read-only`/`read-write`/`full` presets, or `gitFetch` (GET-only + `git-upload-pack`), `gitPush` (adds `git-receive-pack`, opt-in). |
| `exceptions.<e>.protocol` | `rest` | `rest` or `mcp` (initialize-only rules). |
| `localServices.<n>` | — | `{host, port, allowedIps, protocol, access}` for host-local/private endpoints. |
| `extraAllowedRanges` | `[]` | Extra CIDRs added to the shared list. |
| `filesystemReadOnly` / `filesystemReadWrite` | includes `/nix/store`, `/sandbox` | Landlock `best_effort` compatibility is fixed. |
| `providers.opencode-go` | enabled | Endpoint host/port, paths, in-image `binaries`, optional `tokenExchange`. `enable = false` drops the provider end to end. |

`lib.policy.mkPolicy` is provider-generic: any `providers.<name>` entry with an
`endpoint`, `paths`, `protocol`/`access`, and optional `policyName` generates a
`provider-<name>` network policy (or `opencode-inference` for `opencode-go`).

Every 80/443 endpoint (public-read, zone, local service, provider) shares one
byte-identical `allowed_ips` list: OpenShell's linter rejects overlapping port
endpoints with differing `allowed_ips`. The list is the public IPv4 complement
computed in `lib/public-ips.nix` by range subtraction from the upstream-hardcoded
private/reserved ranges, plus any `extraAllowedRanges` / `localServices` ranges.
Loopback, link-local, unspecified and cloud-metadata addresses are always blocked
by OpenShell regardless of `allowed_ips`.

## Extending the agent

`programs.opencode.openshell.agent.*`:

| Option | Default | Meaning |
| --- | --- | --- |
| `extraPackages` | `[]` | Packages copied into the agent image (and onto PATH). Use for stdio MCP servers and other tools the sandbox needs. |
| `extraBinaries` | `[]` | Absolute in-image executable paths added to the sandbox and provider policies. OpenShell matches `/proc/<pid>/exe`, so name the real binary, not a wrapper. |
| `nix.enable` | `false` | Install single-user Nix in the agent image: adds `nix` to PATH/policy binaries, writes `/etc/nix/nix.conf` with `nix-command flakes` (`sandbox = false`, no build users), makes `/nix` read-write instead of `/nix/store` read-only, and opens built-in read-only zones for `github.com`, `codeload.github.com` (the tarball redirect target) and `cache.nixos.org` so flake evaluation can fetch locked inputs and substitutes. |

An HTTP MCP at `https://mcp.example.com/mcp` needs a zone with
`default = "allow"` and
`exceptions.mcp = { path = "/mcp"; access = "read-write"; }` (POST-capable and
path-specific, so it wins L7 config selection). A host resolving to a private
IP needs its range in `policy.extraAllowedRanges` or `policy.localServices`.
The launcher uploads the host's opencode config, so MCP server definitions in
`programs.opencode.settings` come along automatically. Built-in read-only zones
for `models.opencode.ai` and `registry.npmjs.org` (always), `github.com` and
`codeload.github.com` (with `agent.nix.enable`), `cache.nixos.org` (with
`agent.nix.enable` or `mcp.nix.enable`), and the API hosts of enabled
`mcp.nix`/`mcp.opentofu` servers are merged with consumer zones; a consumer
zone with the same name overrides one.

`programs.opencode.openshell.mounts` is an opt-in list of `{source, target,
readOnly=true}` host bind mounts. **It bypasses upload/download isolation** and
enables `allow_driver_config` and the driver's `enable_bind_mounts`; leaving it
empty keeps the sandbox fully isolated.

Defaults are opinionated but every one is a normal HM option and overridable;
`gateway.extraConfig` appends raw TOML to `gateway.toml`.

## Provider setup

The `opencode-go` provider profile (id `opencode-go`, bearer `OPENCODE_API_KEY`,
endpoints on `opencode.ai:443` for `/inference/go/**`, `/zen/go/**`, and a
read-only `/console/api/v2/config` used by opencode's Go integration) is
imported via `openshell profile import -f` and updated via `openshell profile
update` whenever the generated profile changes (a hash marker in
`$XDG_STATE_HOME/openshell-nix` triggers reconciliation; the update preserves
the gateway's `resource_version` by exporting the live profile first). Every
endpoint carries `allow_encoded_slash = true`: overlapping endpoints must agree
on that metadata, and npm scoped-package paths use `%2F`. The
provider is created once via `openshell provider create --credential
OPENCODE_API_KEY` (key-only form reads the value from the environment, so the
secret never appears in argv). Inside the sandbox opencode sees the credential as
a provider placeholder env var — `auth.json` is deliberately not in the image.

The credential is static: the gateway stores the key and never mints or refreshes
it. After rotating the key in the Console, update the SOPS file, re-apply Home
Manager, then refresh the provider and launch a new sandbox:

```sh
set -a; . <credentialEnvFile>; set +a
openshell provider update opencode-go --credential OPENCODE_API_KEY
```

`policy.providers.opencode-go.enable = false` drops all of it: no policy
endpoints, no profile import, no provider create and no `--provider` on the
launcher.

`credentialEnvFile` accepts **any** env file with an `OPENCODE_API_KEY=...` line
(and `GITHUB_PERSONAL_ACCESS_TOKEN=...` when `mcp.github.enable = true`):
a plain file (`chmod 600`), a sops-nix secret via HM
(`config.sops.secrets."openshell-opencode".path`, which works on Arch too), or
your secret manager's equivalent. It is sourced only inside the activation
script — nothing lands in the Nix store and the key is never shipped to the
sandbox. File permissions are the operator's responsibility.

With `mcp.github.enable = true` and `credentialEnvFile` set, a `github-mcp`
provider profile is generated (`api.github.com:443`, `/**` read-write, bearer
`GITHUB_PERSONAL_ACCESS_TOKEN`, bound to the in-image `github-mcp-server`
binary). The gateway injects a
placeholder for `GITHUB_PERSONAL_ACCESS_TOKEN` into the sandbox and binds the
real credential on matching requests from `github-mcp-server`, just like the
`opencode-go` provider; the launcher attaches both providers. Rotate with
`set -a; . <credentialEnvFile>; set +a; openshell provider update github-mcp
--credential GITHUB_PERSONAL_ACCESS_TOKEN`. When `credentialEnvFile` is unset,
the `github-mcp` provider is omitted and `githubMcpAuth` has no token to inject,
so the MCP server cannot authenticate.

With `agent.nix.enable = true` as well, a third provider profile `github-nix`
binds the **same** token value to the `nix` binary alone, read-only on
`github.com` and its `codeload.github.com` tarball redirect target. It uses the
provider-specific credential env key `GITHUB_NIX_PERSONAL_ACCESS_TOKEN` (the
gateway rejects two attached providers that expose the same credential env
key), while `credentialEnvFile` still defines the token as
`GITHUB_PERSONAL_ACCESS_TOKEN`. The image's `nix.conf` carries
`access-tokens = github.com=openshell:resolve:env:GITHUB_NIX_PERSONAL_ACCESS_TOKEN`;
Nix presents that placeholder in its `Authorization` header and the gateway
rewrites it into the real token, so locked `github:` flake inputs fetch
authenticated (private repos work, and the shared egress IP's anonymous rate
limit no longer applies) while the token itself never enters the image or the
Nix store. Nix reads the placeholder from `nix.conf` rather than an env var,
and the profiles' `binaries` lists keep the MCP server and Nix from presenting
each other's binding. Rotation follows the github-mcp flow, aliasing the
provider-specific env key:
`set -a; . <credentialEnvFile>; set +a; GITHUB_NIX_PERSONAL_ACCESS_TOKEN="$GITHUB_PERSONAL_ACCESS_TOKEN" openshell provider update github-nix --credential GITHUB_NIX_PERSONAL_ACCESS_TOKEN`.

`mcp.nix` and `mcp.opentofu` are credential-less and add no provider: enabling
them only adds the server package/binary to the image and policy, registers it
under `programs.mcp.servers.{nix,opentofu}`, and opens read-only zones for its
fixed API hosts. `mcp.nix` also shares the `cache.nixos.org` zone with
`agent.nix.enable` (NixHub narinfo checks) and needs the write exception on
`search.nixos.org`'s `/backend/**` for the Elasticsearch endpoints its stats
and flake-search tools use.

For short-lived keys, set
`policy.providers.opencode-go.tokenExchange = { tokenEndpoint = ...; clientId =
...; secretEnvFile = ...; }`, where the secret file defines
`OPENSHELL_CLIENT_SECRET`. The profile gets an `oauth2_client_credentials`
refresh and `provider refresh configure` is run at activation
(`--runtime-credentials`). This path is derived from upstream docs and was not
validated against a live gateway.

## Network confinement / IPv6

`allowed_ips` is the public **IPv4** unicast complement (103 CIDRs from
`lib/public-ips.nix`) plus `policy.extraAllowedRanges` and
`policy.localServices.*.allowedIps`. Upstream's `SymbolicIp.matches` requires the
v6 flag to match the CIDR family, so an IPv6 destination cannot match an IPv4
CIDR, and `filter_resolved_addresses`/`proxy.rs` reject any resolved address
outside `allowed_ips`. Hard-blocked v6: `::`, `::1`, `fe80::/10`, IPv4-mapped
blocked ranges; internal v6: `fc00::/7`, `64:ff9b:1::/48`. So IPv6 is denied
implicitly — this flake makes it explicit: `gateway.ipv6DnsEgress` defaults to
`"disabled"`, emitting `policy_dns_ipv6_egress = "disabled"` in the driver table
(empty AAAA answers; dual-stack clients fall back to A). A build-time assertion
fails if any IPv6 CIDR reaches `allowed_ips` while disabled; `lib/policy.nix`
stays generic for consumers who legitimately want IPv6.

For genuinely IPv6-only / NAT64 networks the escape hatch is
`gateway.ipv6DnsEgress = "auto"` (or `"enabled"`) plus `gateway.nat64Prefixes =
[ "64:ff9b:1::/96" ]` (RFC 6052 /32../96, validated by the gateway at startup).
`auto` answers AAAA with synthetic policy-pinned IPv6 placeholders on IPv6-only
supervisor netns; upstream's own `policy_dns_ipv6` tests show they reach only the
pinned upstream, so this is IPv6 traffic but **never** a policy bypass.
`allowed_net_contains` also lets NAT64 addresses whose *embedded* IPv4 is allowed
through — the same allowed IPv4 destination. `gateway.socketPath` and
`gateway.hostGatewayIp` map to `socket_path` / `host_gateway_ip` in the driver
table for both drivers (the latter is docker bridge mode only).

Other protocols need no switches: workload `network=none` (verified before
launch/restart), seccomp socket-domain allowlist `AF_UNIX` /
`AF_NETLINK(NETLINK_ROUTE)` / `AF_INET` / `AF_INET6`, broker only
`SOCK_STREAM/TCP` + `SOCK_DGRAM/UDP` DNS relay (raw sockets, ICMP, general UDP
→ `EPROTONOSUPPORT`), all workload INET sockets `SO_BINDTODEVICE=lo`, Landlock +
seccomp escape blocks, policy DNS answers only hosts in the rules, and every
connection authorized against the current policy.

Operator switches that weaken the posture: `mounts`, `gateway.extraConfig`
(raw TOML appended inside the driver table — duplicate keys, e.g. trying to
override the IPv6 mode, make TOML parsing fail rather than silently win),
`policy.mode = "audit"`, `gateway.disableTls`, and
`gateway.allowUnauthenticatedUsers`. With `disableTls = true` the setup script
registers the gateway as `http://` (plaintext) rather than `https://` (mTLS), and
the gateway skips cert generation.

## Checks

`nix flake check` runs:

- `policy-lint` — offline `openshell policy lint` over 7 generated policies
  (default, audit, no-public-read, zones/gitFetch/mcp/local services, provider,
  git push).
- `public-ips` — an independent stdlib-only Python recomputation of the IPv4
  complement asserts the hardcoded Nix list.
- `home-manager-eval` — evaluates the HM module with stub options and asserts
  the IPv6 invariant: `policy_dns_ipv6_egress = "disabled"` in the generated
  TOML, an IPv6 CIDR in `allowed_ips` fails the build, the `auto` escape hatch
  succeeds, and the docker TOML carries `enable_bind_mounts` + the IPv6 setting
  with no podman-only keys. It also builds the real launcher and setup script
  and checks `--detach`, the plaintext vs TLS scheme, the provider gating, the
  launcher's workdir/config staging, the generic agent extension points, and
  profile reconciliation.
- Package builds — CLI, gateway, supervisor, sandbox, drivers, both images.

## Known ceilings

- `lib/public-ips.nix` hardcodes a vetted 103-CIDR public IPv4 list. IANA can
  allocate new special-use ranges: refresh `excluded` and rerun `nix flake check`
  (the Python check recomputes the complement). OpenShell's prover caps IP
  ranges at 4096; our list is far below that.
- `openshell-nix-preflight` cannot verify Landlock ABI 3 / seccomp notify
  cheaply from userspace; upstream's fail-closed enforcement probe at sandbox
  launch is the real gate, so a bad kernel shows up there, not in preflight.
- `gateway.ipv6DnsEgress = "disabled"` means no egress on genuinely
  IPv6-only/NAT64-only networks; the escape hatch is `auto` + `nat64Prefixes`
  (still policy-mediated, no bypass).
- Rootless Podman + `systemd-resolved`: the `127.0.0.53` stub is unreachable from
  a rootless network namespace. Docker is the workaround (on NixOS also set
  `services.openshell-nix.driver = "docker"`); set
  `programs.opencode.openshell.gateway.computeDriver = "docker"` on any distro.
- Provider paths `/inference/go/**` and `/zen/go/**` come from opencode 2.5.1's
  documented Go endpoints, not a live sandbox trace. Override with
  `policy.providers.opencode-go.paths` once verified, and narrow them then. The
  agent image packages come from this flake's `nixpkgs` input; consumers can
  pin it with `inputs.openshell-nix.inputs.nixpkgs.follows` rather than relying
  on the host Home Manager channel.
- Nonfatal: opencode's websocket upgrade on `opencode.ai:443` is denied (REST
  endpoints reject `Upgrade`) and it falls back to HTTP; the rtk plugin hook is
  absent in opencode 2.5.1.
- `openshell profile lint` is a gateway RPC, so it needs a live gateway; it is
  not part of the offline checks.
- `tokenExchange`/refresh was not exercised against a live gateway.
- `pkgs/agent-image.nix` pins the Ubuntu base image digest per architecture
  (amd64/aarch64). Refresh with a `fakeHash` probe per arch when upstream retags.
- The CLI build skips upstream's ssh tests (`doCheck = false`) because they need
  `/usr/bin/ssh` in the build sandbox; all `-p` crate builds already skip checks.

## Overriding / reusing

- `overlays.default` provides `pkgs.openshell-nix.{cli,gateway,driverPodman,
  driverDocker,supervisor,sandbox,drivers,sandboxImage,supervisorImage,
  githubMcpAuth}`.
- `lib` exposes `publicIps`, `presets`, and `policy` (`mkPolicy`, `toYAML`,
  `allowedIpsFor`) for consumers building their own policies or agent definitions.
- `packages.<system>.opencode-openshell` is the launcher;
  `packages.<system>.agent-image` is the OCI agent image;
  `packages.<system>.github-mcp-server-auth` is the GitHub MCP stdio wrapper
  (requires `GITHUB_PERSONAL_ACCESS_TOKEN`, which OpenShell injects as a
  provider placeholder under credential binding). Set
  `programs.opencode.openshell.mcp.github.enable = true` to include
  it and the `github-mcp-server` binary in the agent image/policy, register it
  under `programs.mcp.servers.github`, and wire the `github-mcp` provider when
  `credentialEnvFile` is set. Set
  `programs.opencode.openshell.mcp.nix.enable = true` or
  `mcp.opentofu.enable = true` to include `mcp-nixos` or
  `opentofu-mcp-server` in the agent image/policy, register it under
  `programs.mcp.servers.{nix,opentofu}`, and open read-only zones for its API
  hosts; neither needs credentials, and `mcp.nix.package` /
  `mcp.opentofu.package` override the package (the `mcp.nix` unstable default
  warns at evaluation while nixpkgs#607352 is unfixed; pin it to a
  stable-channel build until then).
- The agent interface is generic (`agents/opencode.nix` supplies bin, config/auth
  locations, tool list); adding another agent means another `agents/*.nix` and
  wiring, no changes to the policy builder.
