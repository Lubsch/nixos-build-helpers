# For fixDependencies: when a switch changes files of system.path that dbus, polkit or accounts-daemon
# read, reload or restart them. (A module, which tests/default.nix also adds to nixpkgs' system.)
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Services that read files of system.path only when they start or are reloaded. In nixpkgs, their
  # units change with the path of system.path, so that every package change reloads or restarts
  # them. With fixDependencies, the units don't change: ask for it if those files do.
  readers = [
    {
      list = "reload";
      units = [
        (if config.services.dbus.implementation == "broker" then "dbus-broker.service" else "dbus.service")
        "${reloadUserDbus}.service"
      ];
      paths = [
        "etc/dbus-1"
        "share/dbus-1"
      ];
    }
    {
      list = if polkitReloads then "reload" else "restart";
      units = [ "polkit.service" ];
      paths = [ "share/polkit-1" ];
    }
    {
      list = "restart";
      units = [ "accounts-daemon.service" ];
      paths = [
        "share/accountsservice"
        "share/dbus-1/interfaces"
      ];
    }
  ];
  # As nixpkgs does when system.path changes: newer versions reload polkit, older ones restart it.
  # (With fixDependencies, the trigger is what modules/system-path.nix put there.)
  polkitReloads = lib.any (
    v: toString v == "/run/current-system/sw" || toString v == toString config.system.path
  ) config.systemd.services.polkit.reloadTriggers or [ ];
  reloadUserDbus = "nixos-build-helpers-reload-user-dbus";
in
{
  # /run/current-system is still the old system, or missing at boot. Only for active units:
  # switch-to-configuration starts the others in the restart list, even missing ones.
  system.activationScripts.nixosBuildHelpersPackages = {
    supportsDryActivation = true;
    text = ''
      nbhPackagesDiffer() {
        local path
        for path in "$@"; do
          if [[ -e /run/current-system/sw/$path || -e $systemConfig/sw/$path ]] \
            && ! ${pkgs.diffutils}/bin/diff -rqN "/run/current-system/sw/$path" "$systemConfig/sw/$path" &> /dev/null; then
            return 0
          fi
        done
        return 1
      }
      if [[ -e /run/current-system/sw && ! /run/current-system/sw -ef $systemConfig/sw ]]; then
        nbhList=/run/nixos/activation
        if [[ ''${NIXOS_ACTION-} == dry-activate ]]; then nbhList=/run/nixos/dry-activation; fi
        mkdir -p /run/nixos
        ${lib.concatMapStrings (r: ''
          if nbhPackagesDiffer ${toString r.paths}; then
            for nbhUnit in ${toString r.units}; do
              if [[ -e $systemConfig/etc/systemd/system/$nbhUnit ]] \
                && ${config.systemd.package}/bin/systemctl is-active --quiet "$nbhUnit"; then
                echo "$nbhUnit" >> "$nbhList-${r.list}-list"
              fi
            done
          fi
        '') readers}
      fi
    '';
  };

  # The session buses, as their users: root mustn't write to the directories of users.
  systemd.services.${reloadUserDbus} = lib.mkIf config.services.dbus.enable {
    description = "Reload the D-Bus session buses when packages change";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
    };
    reload = ''
      for dir in /run/user/*; do
        [[ -S $dir/systemd/private ]] || continue
        uid=''${dir##*/}
        ${pkgs.util-linux}/bin/setpriv --reuid "$uid" --regid "$(stat -c %g "$dir")" --clear-groups --reset-env \
          ${pkgs.coreutils}/bin/env XDG_RUNTIME_DIR="$dir" \
          ${pkgs.coreutils}/bin/timeout 10 ${config.systemd.package}/bin/systemctl --user reload dbus.service || true
      done
    '';
  };
}
