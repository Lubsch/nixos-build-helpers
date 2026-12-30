# What to do when nixpkgs changed code that the enabled options reimplement or rely on: by default,
# not use those options (`enabled` in ./common.nix) and warn.
{
  config,
  lib,
  nixosBuildHelpersCommon,
  ...
}:
let
  inherit (lib) mkEnableOption;
  inherit (nixosBuildHelpersCommon) wantedOptions changesOf;
  cfg = config.nixosBuildHelpers;

  messages =
    consequence:
    lib.concatLists (
      lib.mapAttrsToList (
        option: wanted:
        let
          changes = changesOf option;
        in
        lib.optional (wanted && changes != [ ])
          "nixosBuildHelpers.${option}: this nixpkgs has a version of ${lib.concatStringsSep " and " changes} that nixos-build-helpers doesn't know. ${consequence}"
      ) wantedOptions
    );
in
{
  options.nixosBuildHelpers = {
    allowUpstreamChanges = mkEnableOption "using the enabled options even if nixpkgs changed code that they reimplement or rely on (see upstream-code.nix). Their output may then differ from nixpkgs'. By default, such an option isn't used, and nixpkgs builds that part of the system";
    failOnUpstreamChanges = mkEnableOption "an error instead of a warning when an enabled option can't be used, because nixpkgs changed code that it reimplements or relies on";
  };

  config = {
    assertions = [
      {
        assertion = !(cfg.allowUpstreamChanges && cfg.failOnUpstreamChanges);
        message = "nixosBuildHelpers.allowUpstreamChanges and failOnUpstreamChanges exclude each other.";
      }
    ]
    ++ lib.optionals cfg.failOnUpstreamChanges (
      map (message: {
        assertion = false;
        inherit message;
      }) (messages "nixos-build-helpers needs an update (failOnUpstreamChanges is set).")
    );
    warnings = lib.optionals (!cfg.failOnUpstreamChanges) (
      messages (
        if cfg.allowUpstreamChanges then
          "The option is used anyway (allowUpstreamChanges), so its output may differ from nixpkgs'."
        else
          "The option is off until nixos-build-helpers is updated: nixpkgs builds that part of the system itself."
      )
    );
  };
}
