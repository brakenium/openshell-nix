{ pkgs }:

# OpenShell v0.1.12, built from source. Mirrors upstream's own split in
# tests/tmachine/artifacts.nix: GNU for gateway/drivers/supervisor, static
# musl for the sandbox runtime. Nothing here downloads a release binary.
let
  inherit (pkgs) lib;
  version = "0.1.12";

  src = pkgs.fetchFromGitHub {
    owner = "ai-openshell";
    repo = "openshell";
    tag = "v${version}";
    hash = "sha256-60jQVGYOa7CeOIbO9hTiN9cx4wB09ANyk9GFYdu+LRQ=";
  };

  # fetchCargoVendor vendors Cargo.lock (including the ai-openshell/cedar git
  # deps) for the whole workspace; one hash serves every -p build.
  cargoHash = "sha256-01vY67xrLbjYOLI6dyQftWo9Lk5Ve7gXqrvJhF+aLw8=";

  postPatch = ''
    substituteInPlace Cargo.toml \
      --replace-fail 'version = "0.0.0"' 'version = "${version}"'
  '';

  # nixpkgs' cargo-setup-hook forces system aws-lc; upstream builds the
  # vendored aws-lc-sys via cmake instead (CMake + bindgen + pkg-config).
  preBuild = "unset AWS_LC_SYS_USE_SYSTEM";

  nativeBuildInputs = [
    pkgs.pkg-config
    pkgs.cmakeMinimal
    pkgs.rustPlatform.bindgenHook
  ];
  # sqlx's libsqlite3-sys needs sqlite3.pc + libsqlite3.so (dev propagates out).
  buildInputs = [
    pkgs.z3
    pkgs.sqlite.dev
  ];

  mkCrate =
    {
      crate,
      pname ? crate,
      targetPkgs ? pkgs,
      native ? nativeBuildInputs,
      inputs ? buildInputs,
    }:
    targetPkgs.rustPlatform.buildRustPackage {
      inherit
        pname
        version
        src
        cargoHash
        postPatch
        preBuild
        ;
      cargoBuildFlags = [
        "-p"
        crate
      ];
      nativeBuildInputs = native;
      buildInputs = inputs;
      doCheck = false; # workspace tests need a live gateway / test guests
      env.OPENSHELL_IMAGE_TAG = version;
      meta = {
        description = "OpenShell ${pname} (built from source)";
        homepage = "https://github.com/ai-openshell/openshell";
        license = lib.licenses.asl20;
        mainProgram = pname;
      };
    };

  # Fallback CLI expression, modelled on nixpkgs' pkgs/by-name/op/openshell.
  cliLocal = mkCrate {
    crate = "openshell-cli";
    pname = "openshell";
  };

  cli =
    if pkgs ? openshell then
      pkgs.openshell.overrideAttrs (old: {
        inherit
          version
          src
          cargoHash
          preBuild
          ;
        __intentionallyOverridingVersion = true;
        postPatch = postPatch + ''
          substituteInPlace Cargo.toml \
            --replace-fail 'members = ["crates/*", "tests/policy-conformance"]' \
                           'members = ["crates/openshell-cli"]'
        '';
        nativeBuildInputs = old.nativeBuildInputs ++ [ pkgs.cmakeMinimal ];
        buildInputs = old.buildInputs ++ [ pkgs.sqlite.dev ];
        doCheck = false; # upstream ssh tests need /usr/bin/ssh in the build sandbox
        meta = old.meta // {
          changelog = "https://github.com/ai-openshell/openshell/releases/tag/v${version}";
          homepage = "https://github.com/ai-openshell/openshell";
        };
      })
    else
      cliLocal;

  gateway = mkCrate { crate = "openshell-gateway"; };
  driverPodman = mkCrate { crate = "openshell-driver-podman"; };
  driverDocker = mkCrate { crate = "openshell-driver-docker"; };
  supervisor = mkCrate { crate = "openshell-supervisor"; };

  # pkgsStatic (musl) for the sandbox only; the other crates
  # need the GNU runtime. z3 is not linked by openshell-sandbox.
  musl = pkgs.pkgsStatic;
  sandbox = mkCrate {
    crate = "openshell-sandbox";
    targetPkgs = musl;
    native = [
      pkgs.pkg-config
      pkgs.cmakeMinimal
      musl.rustPlatform.bindgenHook
    ];
    inputs = [ ];
  };

  drivers = pkgs.symlinkJoin {
    name = "openshell-drivers-${version}";
    paths = [
      driverPodman
      driverDocker
    ];
  };

  # Upstream Dockerfiles: deploy/docker/Dockerfile.sandbox (USER 65532:65532)
  # and Dockerfile.supervisor (USER 65534:65534 + healthcheck).
  sandboxImage = pkgs.dockerTools.buildLayeredImage {
    name = "openshell/sandbox";
    tag = version;
    # extraCommands runs with the layer root as cwd, not the host root.
    extraCommands = ''
      cp ${sandbox}/bin/openshell-sandbox ./openshell-sandbox
      chmod 0555 ./openshell-sandbox
    '';
    config = {
      User = "65532:65532";
      Entrypoint = [ "/openshell-sandbox" ];
    };
  };

  supervisorImage = pkgs.dockerTools.buildLayeredImage {
    name = "openshell/supervisor";
    tag = version;
    contents = [
      pkgs.glibc
      pkgs.cacert
    ];
    extraCommands = ''
      cp ${supervisor}/bin/openshell-supervisor ./openshell-supervisor
      chmod 0555 ./openshell-supervisor
    '';
    config = {
      User = "65534:65534";
      Entrypoint = [ "/openshell-supervisor" ];
      Healthcheck = {
        Test = [
          "CMD"
          "/openshell-supervisor"
          "health"
          "--socket"
          "/run/openshell/health.sock"
        ];
        Interval = 30000000000;
        Timeout = 5000000000;
        StartPeriod = 60000000000;
        Retries = 3;
      };
    };
  };
in
{
  inherit
    version
    src
    cargoHash
    cli
    cliLocal
    gateway
    driverPodman
    driverDocker
    supervisor
    sandbox
    drivers
    sandboxImage
    supervisorImage
    ;
}
