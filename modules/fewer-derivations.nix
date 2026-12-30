# fewerDerivations: fewer derivations between a change and the toplevel
{
  config,
  lib,
  pkgs,
  options,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkIf mkForce mkEnableOption;
  inherit (nixosBuildHelpersCommon)
    enabled
    overlay
    upstreamBuild
    atActivation
    ;

  # Upstream's snippet, with the paths of /etc replaced, and without depending on them
  overlayActivationCommands =
    let
      inherit (config.system.build) etc etcMetadataImage etcBasedir;
      plain = s: builtins.unsafeDiscardStringContext "${s}";
      commands = upstreamBuild "etcActivationCommands";
    in
    builtins.appendContext
      (builtins.replaceStrings
        [
          "${plain etc}/etc"
          (plain etcMetadataImage)
          (plain etcBasedir)
        ]
        [
          atActivation.etc
          atActivation.image
          atActivation.basedir
        ]
        (plain commands)
      )
      (
        removeAttrs (builtins.getContext commands) (
          lib.attrNames (builtins.getContext "${etc}${etcMetadataImage}${etcBasedir}")
        )
      );

  # Text that refers to no store paths can be written at evaluation time, without a derivation.
  # (Not if it mentions store paths without context: a derivation would find those references.)
  isPlainText = text: !builtins.hasContext text && !lib.hasInfix builtins.storeDir text;
in
{
  options.nixosBuildHelpers = {
    fewerDerivations = mkEnableOption "fewer derivations on the way from a change to the toplevel: `environment.etc.*.text` that refers to no store paths is written at evaluation time (`builtins.toFile`), the activation script and boot.json don't depend on /etc, and with `systemdUnits`, units are written by the units' derivation instead of one derivation each";
  };

  # Extend the submodule of environment.etc with a stronger definition of `source`.
  options.environment.etc = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        {
          name,
          config,
          options,
          ...
        }:
        {
          config.source = mkIf (enabled.fewerDerivations && config.text != null && isPlainText config.text) (
            # upstream: mkDerivedConfig options.text (pkgs.writeText name')
            lib.mkOverride ((options.text.highestPrio or lib.modules.defaultOverridePriority) - 1) (
              # writeText sanitizes the name, toFile rejects e.g. `@` and spaces
              builtins.toFile (lib.strings.sanitizeDerivationName (
                "etc-" + lib.replaceStrings [ "/" ] [ "-" ] name
              )) config.text
            )
          );
        }
      )
    );
  };

  config = lib.mkMerge [
    (mkIf enabled.fewerDerivations {
      system.systemBuilderCommands = lib.optionalString overlay ''
        ln -s ${config.system.build.etcMetadataImage} $out/etc-metadata-image
        ln -s ${config.system.build.etcBasedir} $out/etc-basedir
      '';
    })

    # The conditions are inside of what upstreamBuild and nixosInitBootspecFields read, which they depend on.
    {
      system.build = lib.optionalAttrs overlay {
        etcActivationCommands = mkIf enabled.fewerDerivations (mkForce overlayActivationCommands);
      };
      boot.bootspec.extensions."org.nixos.nixos-init.v1" =
        mkIf (enabled.fewerDerivations && overlay) {
          etc_metadata_image = mkForce null;
          etc_basedir = mkForce null;
        };
    }

    (mkIf (enabled.fewerDerivations && overlay) {

      # nixos-init's bootspec extension refers to /etc. Add those paths in the toplevel builder,
      # so that boot.json's derivation doesn't depend on /etc.
      boot.bootspec.writer = mkForce ''
        ${options.boot.bootspec.writer.default}
        ${lib.getExe pkgs.buildPackages.jq} --sort-keys \
          --arg image ${config.system.build.etcMetadataImage} --arg basedir ${config.system.build.etcBasedir} \
          '."org.nixos.nixos-init.v1" += { etc_metadata_image: $image, etc_basedir: $basedir }' \
          $out/${config.boot.bootspec.filename} > bootspec.tmp
        mv bootspec.tmp $out/${config.boot.bootspec.filename}
      '';
    })
  ];
}
