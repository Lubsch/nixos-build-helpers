# wrappers: skip suid-sgid-wrappers when its wrappers are in place (changes behaviour)
{
  config,
  lib,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkForce mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    upstream
    ;

  # suid-sgid-wrappers: upstream's script, skipped when the wrappers it would create are in place.
  # sysinit-reactivation.target restarts the unit on every switch, and the script starts ~5
  # processes per wrapper (cp, chmod, chown, chmod; setcap), ~65-110 ms for 11 wrappers, though
  # the script rarely changes (it was the same in 24 generations in a row on one machine).
  # After a run, a stamp records the hash of the script and the directory it made. A later run
  # with the same script skips when /run/wrappers/bin is still that directory and every wrapper is
  # in it. Bash builtins only, so a skip starts no process. The upstream script is unchanged, so a
  # changed or new wrapper, a reboot (/run is a tmpfs) or a run without this option (a new
  # directory) makes it run again. Not restored by a skip: a wrapper whose mode, owner or contents
  # someone changed by hand (deleting one is noticed).
  upstreamWrappersScript = upstream.systemd.services.suid-sgid-wrappers.script;
  wrappersDir = config.security.wrapperDir;
  wrappersStamp = "${dirOf wrappersDir}/.nixos-build-helpers-stamp";
  wrapperPrograms = map (w: w.program) (
    lib.filter (w: w.enable) (lib.attrValues config.security.wrappers)
  );
  wrappersScriptHash = builtins.hashString "sha256" (
    builtins.unsafeDiscardStringContext upstreamWrappersScript
  );
  wrappersPresent = lib.concatMapStrings (
    p: " && -e ${wrappersDir}/${lib.escapeShellArg p}"
  ) wrapperPrograms;
  wrappersScript = ''
    # nixosBuildHelpers.wrappers: skip when this script already made the wrappers in place.
    if [[ -e ${wrappersStamp} ]]; then
      { read -r hash; read -r dir; } < ${wrappersStamp} || true
      if [[ $hash == ${wrappersScriptHash} && -n $dir && ${wrappersDir} -ef $dir${wrappersPresent} ]]; then
        exit 0
      fi
    fi
    rm -f ${wrappersStamp}

    ${upstreamWrappersScript}

    # Only reached when everything above succeeded (unit scripts run with `set -e`).
    printf '%s\n' ${wrappersScriptHash} "$wrapperDir" > ${wrappersStamp}
  '';
in
{
  options.nixosBuildHelpers = {
    wrappers = mkEnableOption "skipping upstream's suid-sgid-wrappers script when the wrappers it would create are in place (every switch restarts it: ~65-110 ms). Unlike most options, this changes behaviour: a switch no longer restores a wrapper changed by hand (see docs/design.md)";
  };

  config = lib.mkMerge [
    (mkIf (enabled.wrappers && upstream.systemd.services ? suid-sgid-wrappers) {
      systemd.services.suid-sgid-wrappers.script = mkForce wrappersScript;
    })
  ];
}
