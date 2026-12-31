# buildEnv and fixDependencies: how system.path is built, and what refers to it
{
  config,
  lib,
  options,
  pkgs,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    exe
    isOthers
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

  # With fixDependencies, the settings of nixpkgs that make /etc and the units of most systems depend
  # on system.path get this instead: the same system.path at run time, without a dependency.
  # config.system.path itself stays the real one, so whatever else uses it works as with nixpkgs, and
  # only costs what it costs there.
  atRunTime = "/run/current-system/sw";
  isSystemPath = v: lib.isDerivation v && v.outPath == config.system.path.outPath;
  resolveAtRunTime = map (v: if enabled.fixDependencies && isSystemPath v then atRunTime else v);
  # Instead of nixpkgs' definition, but not of one with mkForce
  instead = lib.mkOverride 99;
in
{
  options.nixosBuildHelpers = {
    buildEnv = mkEnableOption "the faster builder for `system.path`";
    fixDependencies = mkEnableOption "removing the dependencies on `system.path` (of /etc, units, …): the settings of dbus, terminfo, polkit, accounts-daemon and GNOME that refer to it use /run/current-system/sw, so /etc and units build in parallel with it and aren't rebuilt when only packages change. dbus, polkit and accounts-daemon are reloaded or restarted when files they read changed, not on every package change (see docs/design.md)";
  };

  options.system.path = lib.mkOption {
    apply = path: if enabled.buildEnv then systemPath else path;
  };

  options.services.dbus.packages = lib.mkOption { apply = resolveAtRunTime; };

  options.systemd.services = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          # In one or the other, depending on nixpkgs' version
          options.restartTriggers = lib.mkOption {
            apply = if name == "polkit" then resolveAtRunTime else lib.id;
          };
          options.reloadTriggers = lib.mkOption {
            apply = if name == "polkit" then resolveAtRunTime else lib.id;
          };
        }
      )
    );
  };

  config = lib.mkMerge [

    (mkIf enabled.fixDependencies (import ../lib/reload-for-packages.nix { inherit config lib pkgs; }))

    (mkIf enabled.fixDependencies {
      environment.etc.terminfo.source = instead "${atRunTime}/share/terminfo";
      systemd.services.accounts-daemon = mkIf config.services.accounts-daemon.enable {
        environment.XDG_DATA_DIRS = instead "${atRunTime}/share";
      };
      # GNOME's
      environment.sessionVariables.NAUTILUS_4_EXTENSION_DIR = mkIf (lib.any (
        d: isOthers d && d.value ? NAUTILUS_4_EXTENSION_DIR
      ) options.environment.sessionVariables.definitionsWithLocations) (
        instead "${atRunTime}/lib/nautilus/extensions-4"
      );
    })
  ];
}
