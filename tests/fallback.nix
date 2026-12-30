# With a nixpkgs whose code nixos-build-helpers doesn't know, the options concerned aren't used, and
# nixpkgs builds those parts. Only evaluated: systems with the same derivation are the same.
{
  lib,
  pkgs,
  nixpkgs,
  mkSystem,
  config,
}:
let
  code = import ../upstream-code.nix;
  # upstream-code.nix as if nixpkgs had changed what `changed` selects, or everything
  unknown = changed: code // {
    reimplemented = map (r: if changed r then r // { known = [ ]; } else r) code.reimplemented;
  };
  allUnknown = unknown (_: true) // {
    systemPathUses = code.systemPathUses // { known = [ ]; };
    nixosInitBootspecFields = [ ];
  };
  system =
    overlay: upstreamCode: options:
    (mkSystem {
      inherit overlay;
      config = {
        imports = [ config ];
        _module.args.nixosBuildHelpersUpstreamCode = upstreamCode;
      };
      options = {
        failOnUpstreamChanges = false;
        ${if overlay then "etcOverlay" else "etc"} = true;
        systemdUnits = true;
        buildEnv = true;
        fixDependencies = true;
        fewerDerivations = true;
        toplevel = true;
      }
      // options;
    }).config;
  drv = c: c.system.build.toplevel.drvPath;
  ourWarnings = c: lib.filter (lib.hasPrefix "nixosBuildHelpers.") c.warnings;
  ourFailures = c: lib.filter (a: !a.assertion && lib.hasPrefix "nixosBuildHelpers." a.message) c.assertions;

  # Without nixos-build-helpers
  plain =
    (nixpkgs.lib.nixosSystem {
      specialArgs.overlay = true;
      modules = [
        config
        { nixpkgs.pkgs = pkgs; }
      ];
    }).config;
  all = system true allUnknown {
    switchToConfiguration = true;
    systemdBoot = true;
  };
  units = r: r.options == [ "systemdUnits" ];
  one = system false (unknown units) { };
  oneOff = system false code { systemdUnits = false; };
  strict = system false (unknown units) { failOnUpstreamChanges = true; };
  used = system false (unknown units) { allowUpstreamChanges = true; };
  allUsed = system false code { };

  checks = {
    "everything unknown: the system nixpkgs builds" = drv all == drv plain;
    "everything unknown: a warning per option" = lib.length (ourWarnings all) == 8;
    "one piece unknown: the system without that option" = drv one == drv oneOff;
    "one piece unknown: one warning" = lib.length (ourWarnings one) == 1;
    "nothing unknown: no warnings" = ourWarnings allUsed == [ ];
    "failOnUpstreamChanges: an error, no warning" = lib.length (ourFailures strict) == 1 && ourWarnings strict == [ ];
    "allowUpstreamChanges: used anyway, with a warning" =
      drv used == drv allUsed && lib.length (ourWarnings used) == 1;
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
pkgs.runCommand "test-fallback" { failed = lib.concatLines failed; } ''
  [ -z "$failed" ] || { printf 'FAIL: %s' "$failed"; exit 1; }
  touch $out
''
