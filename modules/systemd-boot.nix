# systemdBoot: a systemd-boot installer in Rust (changes behaviour)
{
  config,
  lib,
  pkgs,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkForce mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    upstreamBuild
    ;

  # Upstream's installer script, running src/systemd_boot.rs instead of its builder. That gets the
  # builder's path: it reads this system's values from it, and runs it for what it doesn't do.
  systemdBootInstaller = pkgs.runCommand "install-systemd-boot.sh" {
    preferLocalBuild = true;
    allowSubstitutes = false;
    upstreamInstaller = upstreamBuild "installBootLoader";
  } ''
    run=$(grep -xE '${builtins.storeDir}/[a-z0-9]*-systemd-boot/bin/systemd-boot "\$@"' "$upstreamInstaller") || {
      echo "nixosBuildHelpers.systemdBoot: upstream's installer runs its builder differently. nixos-build-helpers needs an update." >&2
      exit 1
    }
    substitute "$upstreamInstaller" "$out" \
      --replace-fail "$run" "${lib.getExe (pkgs.callPackage ../package.nix { })} systemd-boot $run"
    chmod +x "$out"
  '';
in
{
  options.nixosBuildHelpers = {
    systemdBoot = mkEnableOption "a systemd-boot installer in Rust instead of Python. It runs nixpkgs' for what it doesn't do: installing or updating the boot loader (only when the systemd package changes) and initrds with secrets. Unlike the other options, this changes behaviour (see docs/design.md)";
  };

  # The condition is inside of what upstreamBuild reads, which it depends on.
  config.system.build = lib.optionalAttrs config.boot.loader.systemd-boot.enable {
    installBootLoader = mkIf enabled.systemdBoot (mkForce systemdBootInstaller);
    # For the VM test, which compares what both write to the ESP.
    upstreamInstallBootLoader = mkIf enabled.systemdBoot (upstreamBuild "installBootLoader");
  };
}
