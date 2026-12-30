# Compare our generateUnits with nixpkgs' on a made-up systemd package, with what the real one
# doesn't have (now): symlinks out of the directory of the units.
{
  lib,
  runCommand,
  testers,
  compare,
  # The systems whose generateUnits to compare
  reference,
  ours,
}:
let
  systemd = runCommand "nbh-fixture-systemd" { } ''
    mkdir -p $out/example/systemd/shared
    cd $out/example/systemd
    for f in same target; do echo "[Unit] # $f" > shared/$f.service; done
    ln -s target.service shared/hop.service
    for type in system user; do
      mkdir -p $type/nbh.target.wants
      echo "[Unit]" > $type/plain.service
      # Within the directory: copied
      ln -s plain.service $type/alias.service
      ln -s ./plain.service $type/dot.service
      # Out of it: replaced by a link to what it resolves to, with the name of that
      ln -s ../shared/same.service $type/same.service
      ln -s ../shared/target.service $type/renamed.service
      ln -s ../shared/hop.service $type/hops.service
      ln -s ../shared/missing.service $type/dangling.service
      # .wants: only what points to a unit that's there
      ln -s ../plain.service ../same.service ../not-installed.service $type/nbh.target.wants/
    done
  '';

  unit = name: text: {
    unit = runCommand "unit-${name}" { inherit text; } ''
      mkdir $out
      echo "$text" > $out/${name}
    '';
  };
  # Upstream's builder adds a link to multi-user.target.wants for `system`
  units."nbh.service" = unit "nbh.service" "[Service]" // {
    wantedBy = [ "multi-user.target" ];
  };

  unitsOf = system: system._module.args.utils.systemdUtils.lib.generateUnits;
  mkUnits =
    args: system:
    unitsOf system (
      {
        type = "system";
        inherit units;
        upstreamUnits = [ ];
        upstreamWants = [ ];
        packages = [ ];
        package = systemd;
      }
      // args
    );

  within = [
    "plain.service"
    "alias.service"
    "dot.service"
  ];
  cases = {
    within.upstreamUnits = within;
    same.upstreamUnits = [ "same.service" ];
    renamed.upstreamUnits = [ "renamed.service" ];
    hops.upstreamUnits = [ "hops.service" ];
    wants = {
      upstreamUnits = within ++ [ "same.service" ];
      upstreamWants = [ "nbh.target.wants" ];
    };
    user = {
      type = "user";
      upstreamUnits = within ++ [
        "same.service"
        "renamed.service"
      ];
      upstreamWants = [ "nbh.target.wants" ];
    };
  };

  # Both must reject these.
  failing = {
    missing.upstreamUnits = [ "missing.service" ];
    dangling.upstreamUnits = [ "dangling.service" ];
    missingWants.upstreamWants = [ "missing.target.wants" ];
    # Both resolve to target.service
    sameTarget.upstreamUnits = [
      "renamed.service"
      "hops.service"
    ];
  };
in
runCommand "test-units" { } ''
  failed=0
  ${lib.concatStrings (
    lib.mapAttrsToList (name: args: ''
      echo "== ${name}"
      ${compare} ${mkUnits args reference} ${mkUnits args ours} || failed=1
    '') cases
  )}
  ${lib.concatStrings (
    lib.mapAttrsToList (name: args: ''
      echo "== ${name} (must fail)"
      echo "  reference: ${testers.testBuildFailure (mkUnits args reference)}"
      echo "  ours:      ${testers.testBuildFailure (mkUnits args ours)}"
    '') failing
  )}
  [ $failed = 0 ] && touch $out
''
