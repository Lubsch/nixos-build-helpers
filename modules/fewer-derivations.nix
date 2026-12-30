# fewerDerivations: fewer derivations between a change and the toplevel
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

  # Upstream's commands that write the toplevel's boot.json, reading their input from the commands
  # themselves instead of from a derivation: `jq … < <(printf …)`, not `jq … < /nix/store/…-boot.json`
  bootspecWriter =
    (import "${modulesPath}/system/activation/bootspec.nix" {
      inherit config lib;
      pkgs = pkgs // {
        writeText =
          name: text:
          if name == "boot.json" then "<(printf %s ${lib.escapeShellArg text})" else pkgs.writeText name text;
      };
    }).options.boot.bootspec.writer.default;

  # Text that refers to no store paths can be written at evaluation time, without a derivation.
  # (Not if it mentions store paths without context: a derivation would find those references.)
  isPlainText = text: !builtins.hasContext text && !lib.hasInfix builtins.storeDir text;
in
{
  options.nixosBuildHelpers = {
    fewerDerivations = mkEnableOption "fewer derivations on the way from a change to the toplevel: `environment.etc.*.text` that refers to no store paths is written at evaluation time (`builtins.toFile`), the activation script doesn't depend on /etc, boot.json's input is part of the toplevel, and with `systemdUnits`, units are written by the units' derivation instead of one derivation each";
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

    # The conditions are inside of what upstreamBuild reads, which they depend on.
    {
      system.build = lib.optionalAttrs overlay {
        etcActivationCommands = mkIf enabled.fewerDerivations (mkForce overlayActivationCommands);
      };
      boot.bootspec.writer = mkIf enabled.fewerDerivations (mkForce bootspecWriter);
    }
  ];
}
