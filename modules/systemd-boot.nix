# systemdBoot: a patched systemd-boot installer (changes behaviour)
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

  # Upstream's systemd-boot installer with ../patches/systemd-boot-builder.patch applied to its
  # builder (see docs/design.md). The builder is the template with this system's values filled in, so
  # it's patched at build time, where upstream's installer names it: the patch's context has none
  # of those values. Run byte-compiled, without `site` (stdlib only), from a second output.
  systemdBootInstaller = pkgs.runCommand "install-systemd-boot.sh" {
    preferLocalBuild = true;
    allowSubstitutes = false;
    outputs = [
      "out"
      "lib"
    ];
    upstreamInstaller = upstreamBuild "installBootLoader";
    nativeBuildInputs = [ pkgs.buildPackages.patch ];
  } ''
    fail() {
      echo "nixosBuildHelpers.systemdBoot: $1. nixos-build-helpers needs an update." >&2
      exit 1
    }
    upstreamBuilder=$(grep -o '${builtins.storeDir}/[a-z0-9]*-systemd-boot/bin/systemd-boot' "$upstreamInstaller") \
      || fail "upstream's installer doesn't run a systemd-boot builder"
    python=$(sed -n '1s|^#! *\(${builtins.storeDir}/[^ ]*/bin/python3[^ ]*\) -B$|\1|p' "$upstreamBuilder")
    [[ -n $python ]] || fail "the builder's interpreter line changed"

    cp "$upstreamBuilder" systemd-boot-builder.py
    chmod u+w systemd-boot-builder.py
    patch -p1 --forward --no-backup-if-mismatch < ${../patches/systemd-boot-builder.patch} \
      || fail "the patch doesn't apply to the builder"

    mkdir "$lib"
    if "$python" -c pass 2>/dev/null; then
      "$python" -c 'import py_compile, sys; py_compile.compile("systemd-boot-builder.py", cfile=sys.argv[1], doraise=True, invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)' "$lib/systemd-boot.pyc"
      run="$python -BS $lib/systemd-boot.pyc"
    else # cross-compiled: the host's python can't run here
      cp systemd-boot-builder.py "$lib/systemd-boot.py"
      run="$python -BS $lib/systemd-boot.py"
    fi
    grep -q "^$upstreamBuilder \"\$@\"$" "$upstreamInstaller" || fail "upstream's installer runs its builder differently"
    sed "s|^$upstreamBuilder \"\$@\"$|$run \"\$@\"|" "$upstreamInstaller" > "$out"
    chmod +x "$out"
  '';
in
{
  options.nixosBuildHelpers = {
    systemdBoot = mkEnableOption "a patched systemd-boot installer that starts fewer processes (no nix-env, check-mountpoints or an empty copy-extra-files script; bootctl only when the systemd package changes) and runs byte-compiled. Unlike the other options, this changes behaviour (see docs/design.md)";
  };

  # The condition is inside of what upstreamBuild reads, which it depends on.
  config.system.build = lib.optionalAttrs config.boot.loader.systemd-boot.enable {
    installBootLoader = mkIf enabled.systemdBoot (mkForce systemdBootInstaller);
    # For the VM test, which compares what both write to the ESP.
    upstreamInstallBootLoader = mkIf enabled.systemdBoot (upstreamBuild "installBootLoader");
  };
}
