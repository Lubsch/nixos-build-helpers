# Every option is a module of its own (buildEnv and fixDependencies, etc and etcOverlay share one).
{
  lib,
  nixosBuildHelpersCommon,
  ...
}:
{
  imports = [
    ./modules/common.nix
    ./modules/upstream-changes.nix
    # The same system, built faster
    ./modules/etc.nix
    ./modules/systemd-units.nix
    ./modules/system-path.nix
    ./modules/fewer-derivations.nix
    ./modules/toplevel.nix
    # Faster switches, which change behaviour
    ./modules/switch-to-configuration.nix
    ./modules/systemd-boot.nix
    ./modules/wrappers.nix
  ];

  config = lib.mkIf (lib.any lib.id (lib.attrValues nixosBuildHelpersCommon.enabled)) {
    # Keep the builder in the store, so that offline rebuilds work after garbage collection.
    system.extraDependencies = [ nixosBuildHelpersCommon.nixos-build-helpers ];
  };
}
