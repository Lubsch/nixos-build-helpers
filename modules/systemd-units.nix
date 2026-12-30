# systemdUnits: system-, user-, initrd- and nspawn-units
{
  config,
  lib,
  pkgs,
  modulesPath,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkForce mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    exe
    stdenvState
    ;

  upstreamUtils = import "${modulesPath}/../lib/utils.nix" { inherit lib config pkgs; };

  # Same signature as upstream, which the hash in upstream-code.nix includes.
  generateUnits =
    {
      allowCollisions ? true,
      type,
      units,
      upstreamUnits,
      upstreamWants,
      packages ? config.systemd.packages,
      package ? config.systemd.package,
    }:
    pkgs.runCommand "${type}-units" {
      __structuredAttrs = true;
      args = stdenvState.args { };
      preferLocalBuild = true;
      allowSubstitutes = false;
      outputs = [ "out" ] ++ lib.optional enabled.fewerDerivations "files";
      inherit
        allowCollisions
        type
        upstreamUnits
        upstreamWants
        packages
        package
        ;
      inherit (config.systemd) defaultUnit ctrlAltDelUnit;
      units = lib.mapAttrs (
        name: u:
        let
          inline = enabled.fewerDerivations && isMadeFromText name u;
        in
        {
          # With fewerDerivations, the unit files are written to the `files` output instead of
          # one derivation each, unless their derivation was replaced.
          unit = if inline then null else "${u.unit}";
          text = if inline && u.enable then u.text or "" else null;
          overrideStrategy = u.overrideStrategy or "asDropinIfExists";
          aliases = u.aliases or [ ];
          wantedBy = u.wantedBy or [ ];
          upheldBy = u.upheldBy or [ ];
          requiredBy = u.requiredBy or [ ];
        }
      ) units;
    } "${exe} generate-units";

  # Whether a unit's derivation is still upstream's makeUnit of its text.
  isMadeFromText =
    name: u:
    let
      drvName = "unit-${upstreamUtils.systemdUtils.lib.mkPathSafeName name}";
    in
    if u.enable then
      u.unit.name or null == drvName && u.unit.text or null == u.text or ""
    else
      u.unit.name or null == "${drvName}-disabled";
in
{
  options.nixosBuildHelpers = {
    systemdUnits = mkEnableOption "the faster builder for systemd units (system-units, user-units, initrd-units, nspawn-units)";
  };

  config = lib.mkMerge [
    {
      # (mkIf around the whole definition would need `enabled`, itself a module argument, to know
      # which module arguments there are.)
      _module.args.utils = mkIf enabled.systemdUnits (
        mkForce (lib.recursiveUpdate upstreamUtils { systemdUtils.lib = { inherit generateUnits; }; })
      );
    }
  ];
}
