{ config, lib, ... }:
let
  cfg = config.services.openshell-nix;
in
{
  options.services.openshell-nix = {
    enable = lib.mkEnableOption "host prerequisites for the openshell-nix Home Manager module";

    driver = lib.mkOption {
      type = lib.types.enum [
        "podman"
        "docker"
      ];
      default = "podman";
      description = "Container engine for the gateway. Must match programs.opencode.openshell.gateway.computeDriver.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = "User whose Home Manager profile runs the gateway (needs lingering for unattended user units).";
    };

    linger = lib.mkOption {
      type = lib.types.bool;
      default = true;
    };
  };

  # rootless Podman is the default and only unprivileged option;
  # the `driver` knob switches to the Docker daemon when that is what the
  # operator wants. Ceiling: rootless Podman plus systemd-resolved needs care —
  # systemd-resolved's stub listener (127.0.0.53) is not reachable from a
  # rootless container's network namespace, so sandboxes need a real resolver
  # or an explicit DNS config. Docker avoids that but runs rootful; when
  # switching, also set gateway.computeDriver = "docker".
  config = lib.mkIf cfg.enable {
    virtualisation.podman.enable = cfg.driver == "podman";
    virtualisation.docker.enable = cfg.driver == "docker";

    users.users.${cfg.user} = {
      inherit (cfg) linger;
      autoSubUidGidRange = true; # /etc/subuid + /etc/subgid for rootless Podman
    };

    # cgroups v2 is required by rootless Podman; NixOS enables it by default
    # (systemd.unifiedCgroupHierarchy). Leave it alone rather than forcing it.
  };
}
