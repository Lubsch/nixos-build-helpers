# buildEnv and fixDependencies: how system.path is built, and what refers to it
{
  config,
  lib,
  pkgs,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkForce mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    exe
    upstream
    upstreamCode
    postBuildTools
    ;

  inherit (postBuildTools)
    installInfoLoop
    installInfoAtOnce
    mimeUpdate
    mimeUpdateByUs
    ;

  # system.path as it's built: upstream's, with buildEnv by our builder.
  systemPath =
    if enabled.buildEnv then
      upstream.system.path.overrideAttrs (
        old:
        {
          buildCommand = ''
            ${exe} build-env
            eval "$postBuild"
          '';
          postBuild = builtins.replaceStrings [ installInfoLoop mimeUpdate ] [
            installInfoAtOnce
            mimeUpdateByUs
          ] old.postBuild;
        }
        // lib.optionalAttrs (canSkipStdenv upstream.system.path) withoutStdenv
      )
    else
      upstream.system.path;

  # Run a buildCommand without stdenv's setup, which takes ~35 ms of system.path's build: what of
  # it a buildCommand without inputs sees, i.e. its shell options, exports and PATH (see
  # upstream-code.nix, whose `stdenv` tests/upstream.nix compares with stdenv's setup). Not its
  # functions: canSkipStdenv keeps stdenv for a postBuild that mentions one.
  withoutStdenv =
    let
      inherit (pkgs.stdenv) shell;
    in
    {
      realBuilder = shell;
      args = [
        "-c"
        ''
          . "$NIX_ATTRS_SH_FILE"
          set -e -o pipefail
          shopt -s inherit_errexit nullglob
          for o in "''${!outputs[@]}"; do export "$o=''${outputs[$o]}"; done
          export PATH=${lib.makeBinPath pkgs.stdenv.initialPath} \
            SHELL=${shell} CONFIG_SHELL=${shell} shell=${shell} \
            SOURCE_DATE_EPOCH="''${SOURCE_DATE_EPOCH:-315532800}" TZ=UTC GZIP_NO_TIMESTAMPS=1 \
            SSL_CERT_FILE=/no-cert-file.crt NIX_SSL_CERT_FILE=/no-cert-file.crt
          eval "$buildCommand"
        ''
      ];
    };

  canSkipStdenv =
    drv:
    let
      words = lib.filter (w: lib.isString w && w != "") (
        builtins.split "[^[:alnum:]_]+" (drv.drvAttrs.postBuild or "")
      );
      stdenvFunctions = lib.genAttrs upstreamCode.stdenv.functions (_: null);
    in
    # Setup hooks of inputs would add to PATH or define functions
    lib.all (a: drv.drvAttrs.${a} or [ ] == [ ]) [
      "buildInputs"
      "nativeBuildInputs"
      "propagatedBuildInputs"
      "propagatedNativeBuildInputs"
      "depsBuildBuild"
      "depsBuildBuildPropagated"
      "depsBuildTarget"
      "depsBuildTargetPropagated"
      "depsHostHost"
      "depsHostHostPropagated"
      "depsTargetTarget"
      "depsTargetTargetPropagated"
    ]
    && drv.drvAttrs.__structuredAttrs or false
    && !lib.any (w: stdenvFunctions ? ${w}) words;

  # With fixDependencies, what modules get as config.system.path: the same attributes, but
  # interpolated it's /run/current-system/sw, without string context. So whatever refers to it
  # (dbus' service directories, /etc/terminfo, crontabs, unit environments, restartTriggers, …)
  # resolves it at run time, and doesn't depend on it at build time. The toplevel links the real one.
  systemPathAtRunTime = systemPath // {
    outPath = "/run/current-system/sw";
  };
in
{
  options.nixosBuildHelpers = {
    buildEnv = mkEnableOption "the faster builder for `system.path`";
    fixDependencies = mkEnableOption "removing the dependencies on `system.path` (of /etc, units, …): `config.system.path` refers to /run/current-system/sw, so they build in parallel and aren't rebuilt when only packages change. Services that were restarted on every package change because they referred to it (polkit's restartTriggers, accounts-daemon's XDG_DATA_DIRS) aren't anymore (see docs/design.md)";
  };

  config = lib.mkMerge [
    (mkIf (enabled.buildEnv && !enabled.fixDependencies) {
      system.path = mkForce systemPath;
    })

    (mkIf enabled.fixDependencies {
      system.path = mkForce systemPathAtRunTime;
      # The real one, e.g. for `nix build .#nixosConfigurations.<name>.config.system.build.systemPath`
      system.build.systemPath = systemPath;
      # Upstream's builder linked config.system.path, i.e. /run/current-system/sw, before this.
      system.systemBuilderCommands = ''
        if [[ $(readlink "$out/sw") != ${systemPathAtRunTime} ]]; then
          echo "nixosBuildHelpers.fixDependencies: the toplevel no longer links config.system.path as sw. nixos-build-helpers needs an update." >&2
          exit 1
        fi
        ln -sfn ${systemPath} $out/sw
      '';
    })
  ];
}
