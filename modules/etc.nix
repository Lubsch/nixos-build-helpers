# etc and etcOverlay: /etc and its metadata image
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
    overlay
    atActivation
    ;

  # Only the attributes our builders read. Passing whole entries would put e.g. every `text` into
  # the derivation a second time.
  etcEntries = map (f: {
    source = "${f.source}"; # like upstream: forces local paths into the store
    inherit (f)
      target
      mode
      user
      group
      uid
      gid
      ;
  }) (lib.filter (f: f.enable) (lib.attrValues config.environment.etc));

  # /etc, and with etcOverlay its metadata image as a second output: they're built from the same
  # inputs, so one derivation saves scheduling one. Not stdenv, because its setup can't handle
  # the output name, which gives the image upstream's name: <hash>-etc-metadata.erofs.
  etc =
    if enabled.etcOverlay then
      derivation {
        name = "etc";
        inherit (pkgs.stdenv.buildPlatform) system;
        outputs = [
          "out"
          "metadata.erofs"
        ];
        __structuredAttrs = true;
        preferLocalBuild = true;
        allowSubstitutes = false;
        entries = etcEntries;
        builder = "${pkgs.buildPackages.bash}/bin/bash";
        args = [
          "-euc"
          (with pkgs.buildPackages; ''
            source "$NIX_ATTRS_SH_FILE"
            image=''${outputs[metadata.erofs]}
            out=''${outputs[out]} ${exe} build-etc
            ${exe} build-composefs-dump > etc-dump
            ${composefs}/bin/mkcomposefs --from-file etc-dump "$image"
            ${erofs-utils}/bin/fsck.erofs "$image"
          '')
        ];
      }
    else
      pkgs.runCommandLocal "etc" {
        __structuredAttrs = true;
        args = stdenvState.args { };
        entries = etcEntries;
      } "${exe} build-etc";
in
{
  options.nixosBuildHelpers = {
    etc = mkEnableOption "the faster builder for `system.build.etc`";
    etcOverlay = mkEnableOption "the faster builder for `system.build.etcMetadataImage` (used with `system.etc.overlay`). Implies `etc`";
  };

  config = lib.mkMerge [
    (mkIf (enabled.etc || enabled.etcOverlay) {
      # Also needed with the overlay: switch-to-configuration compares the units in
      # $toplevel/etc with the running ones, and the overlay's activation script compares it to
      # /run/current-system/etc to decide whether to remount.
      system.build.etc = mkForce (
        etc
        // {
          # Needed by the systemd tmpfiles module
          passthru.targets = map (x: x.target) etcEntries;
        }
      );
    })

    (mkIf enabled.etcOverlay {
      system.build.etcMetadataImage = mkForce etc."metadata.erofs";
    })

    (mkIf ((enabled.etc || enabled.etcOverlay || enabled.fewerDerivations) && !overlay) {
      # Upstream's activation refers to its own etc derivation instead of system.build.etc, which
      # would build both. Same as upstream otherwise (the tests compare the toplevels).
      system.build.etcActivationCommands = mkForce ''
        # Set up the statically computed bits of /etc.
        echo "setting up /etc..."
        ${pkgs.perl.withPackages (p: [ p.FileSlurp ])}/bin/perl ${
          builtins.path {
            path = modulesPath + "/system/etc/setup-etc.pl";
            name = "setup-etc.pl";
          }
        } ${if enabled.fewerDerivations then atActivation.etc else "${config.system.build.etc}/etc"}
      '';
    })
  ];
}
