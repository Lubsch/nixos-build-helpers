# buildEnv and fixDependencies: how system.path is built, and what refers to it
{
  config,
  lib,
  pkgs,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    exe
    upstreamPath
    stdenvState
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
      upstreamPath.overrideAttrs (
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
        // lib.optionalAttrs (old.__structuredAttrs or false) { args = stdenvState.args { }; }
      )
    else
      upstreamPath;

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
    fixDependencies = mkEnableOption "removing the dependencies on `system.path` (of /etc, units, …): `config.system.path` refers to /run/current-system/sw, so they build in parallel and aren't rebuilt when only packages change. dbus, polkit and accounts-daemon are reloaded or restarted when files they read changed, not on every package change (see docs/design.md)";
  };

  options.system.path = lib.mkOption {
    apply =
      path:
      if enabled.fixDependencies then
        systemPathAtRunTime
      else if enabled.buildEnv then
        systemPath
      else
        path;
  };

  config = lib.mkMerge [

    (mkIf enabled.fixDependencies (import ../lib/reload-for-packages.nix { inherit config lib pkgs; }))

    (mkIf enabled.fixDependencies {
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
