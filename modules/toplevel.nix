# toplevel: build the toplevel without stdenv's setup, and with fewer processes
{
  lib,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (nixosBuildHelpersCommon) enabled stdenvState;
in
{
  options.nixosBuildHelpers = {
    toplevel = lib.mkEnableOption "a faster build of the toplevel, which every change rebuilds: without stdenv's setup, and with bash's own `ln`, `mkdir` and `dirname` instead of a process per link";
  };

  # nixpkgs' build command, run differently
  config.system.systemBuilderArgs = lib.mkIf enabled.toplevel {
    args = stdenvState.args { prelude = ". ${../lib/loadable-builtins.sh}"; };
  };
}
