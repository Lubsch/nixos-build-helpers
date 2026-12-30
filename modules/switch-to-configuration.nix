# switchToConfiguration: a patched switch-to-configuration (changes behaviour)
{
  config,
  lib,
  pkgs,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkEnableOption;
  inherit (nixosBuildHelpersCommon) enabled;

  # switch-to-configuration with ../patches/switch-to-configuration.patch (see docs/design.md).
  upstreamSwitchToConfiguration = lib.getExe pkgs.switch-to-configuration-ng;

  source = pkgs.path + "/pkgs/by-name/sw/switch-to-configuration-ng/src/main.rs";
  switchToConfiguration = pkgs.switch-to-configuration-ng.overrideAttrs (old: {
    patches = old.patches or [ ] ++ [
      ../patches/switch-to-configuration.patch
      # The part that looks different in the versions we know (see upstream-code.nix)
      (
        if lib.hasInfix "fn loaded_from(" (builtins.readFile source) then
          ../patches/switch-to-configuration-fragment-paths-27.05.patch
        else
          ../patches/switch-to-configuration-fragment-paths-26.11.patch
      )
    ];
  });

  specialMountPoints = lib.concatMapStringsSep " | " lib.escapeShellArg (
    # ("" for a system without any)
    [ "" ] ++ map (fs: fs.mountPoint) (lib.attrValues config.boot.specialFileSystems)
  );
in
{
  options.nixosBuildHelpers = {
    switchToConfiguration = mkEnableOption "a patched `switch-to-configuration` that waits less: 10 ms instead of 250 ms for systemd's events to settle, and the user managers are only reexecuted when their systemd or user.conf changes, and only reloaded when something on their unit search path, their generators or what those read changed with the toplevel, the same for the system's systemd, and the unit files of the active units are looked up in one batch of D-Bus calls instead of one call after the other. Unlike the other options, this changes behaviour (see docs/design.md)";
  };

  config = lib.mkMerge [
    (mkIf (enabled.switchToConfiguration && config.system.switch.enable) {
      # Upstream's wrapper, which sets the environment, with the program it wraps replaced.
      # Replacing the program in upstream's builder commands would need them from the system
      # without our options, whose activation script is another one with fewerDerivations.
      system.activatableSystemBuilderCommands = lib.mkAfter ''
        wrapped=$out/bin/.switch-to-configuration-wrapped
        if [[ $(readlink "$wrapped") != ${upstreamSwitchToConfiguration} ]]; then
          echo "nixosBuildHelpers.switchToConfiguration: switch-to-configuration isn't wrapped as before. nixos-build-helpers needs an update." >&2
          exit 1
        fi
        ln -sfn ${lib.getExe switchToConfiguration} "$wrapped"
      '';

      # Upstream's snippet, but the special file systems (/dev, /proc, /run, …) aren't remounted
      # (two processes each) when the last activation mounted them with the same script and the
      # kernel still reports the same mounts. Not at boot: there's no /run/nixos then.
      system.activationScripts.specialfs = lib.mkOverride 99 ''
        specialMount() {
          local device="$1"
          local mountPoint="$2"
          local options="$3"
          local fsType="$4"

          if mountpoint -q "$mountPoint"; then
            local options="remount,$options"
          else
            mkdir -p "$mountPoint"
            chmod 0755 "$mountPoint"
          fi
          mount -t "$fsType" -o "$options" "$device" "$mountPoint"
        }
        # Sets `specialMounts` to the script and these mounts, with their ids and options
        readSpecialMounts() {
          local -a mount
          specialMounts=${config.system.build.earlyMountScript}
          while read -r -a mount; do
            case "''${mount[4]}" in
              ${specialMountPoints}) specialMounts+=$'\n'"''${mount[*]}" ;;
            esac
          done < /proc/self/mountinfo
        }
        specialMounts= lastSpecialMounts=
        if [[ -e /run/nixos/special-mounts ]]; then
          readSpecialMounts
          lastSpecialMounts=$(< /run/nixos/special-mounts)
        fi
        if [[ -z $specialMounts || $specialMounts != "$lastSpecialMounts" ]]; then
          source ${config.system.build.earlyMountScript}
          if [[ -d /run/nixos ]] && (( _localstatus == 0 )); then
            readSpecialMounts
            printf '%s\n' "$specialMounts" > /run/nixos/special-mounts
          fi
        fi
      '';
    })
  ];
}
