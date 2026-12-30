# What several of the options' modules use, as the module argument `nixosBuildHelpersCommon`.
{
  config,
  lib,
  pkgs,
  modulesPath,
  options,
  nixosBuildHelpersUpstreamCode,
  ...
}:
let
  cfg = config.nixosBuildHelpers;
  nixos-build-helpers = pkgs.buildPackages.callPackage ../package.nix { };
  exe = lib.getExe nixos-build-helpers;

  # We wrap upstream's values instead of copying their definitions, to stay in sync with nixpkgs,
  # e.g. with system.path's postBuild.
  # They come from what the modules other than ours define for an option: evaluating the system once
  # more without our options (extendModules) would add ~14% to the evaluation. Our
  # definitions of that option must have their conditions inside (`x = mkIf …`, not
  # `mkIf … { x = …; }`): the conditions depend on this.
  # The values in a definition with mkIf and mkMerge. Others (mkForce, …) keep their `_type`.
  withoutConditions =
    v:
    {
      "if" = lib.optionals v.condition (withoutConditions v.content);
      merge = lib.concatMap withoutConditions v.contents;
    }
    .${v._type or ""} or [ v ];
  isOthers = d: !lib.hasPrefix "${toString ./.}/" (toString d.file);
  definitionsOfOthers = option: map (d: d.value) (lib.filter isOthers option.definitionsWithLocations);
  # system.build.<name> as the other modules define it
  upstreamBuild =
    name:
    (lib.mergeDefinitions [ "system" "build" name ] lib.types.unspecified (
      map (d: {
        inherit (d) file;
        value = d.value.${name};
      }) (lib.filter (d: isOthers d && d.value ? ${name}) options.system.build.definitionsWithLocations)
    )).mergedValue;
  # The script of suid-sgid-wrappers.service as the other modules define it. null if there's no such
  # service, or if a module defines it in a way that only the module system can evaluate.
  upstreamWrappersScript =
    let
      defs = lib.concatMap (
        d:
        map (value: {
          inherit (d) file;
          inherit value;
        }) (withoutConditions d.value.suid-sgid-wrappers)
      ) (
        lib.filter (
          d: isOthers d && d.value ? suid-sgid-wrappers
        ) options.systemd.services.definitionsWithLocations
      );
      isPlain = v: lib.isAttrs v && !(v ? imports || v ? config || v ? options || v ? _type);
    in
    if defs == [ ] || !lib.all (d: isPlain d.value) defs then
      null
    else
      (lib.mergeDefinitions [ "systemd" "services" "suid-sgid-wrappers" "script" ] lib.types.lines (
        map (d: {
          inherit (d) file;
          value = d.value.script;
        }) (lib.filter (d: d.value ? script) defs)
      )).mergedValue;
  upstreamPath = lib.head options.system.path.definitions; # (system-path.nix changes it with `apply`)

  upstreamCode = nixosBuildHelpersUpstreamCode;
  stdenvState = import ../lib/stdenv-state.nix {
    inherit lib;
    inherit (pkgs) stdenvNoCC;
  };
  overlay = config.system.etc.overlay.enable;

  # What this nixpkgs changed of what the options reimplement or rely on (see upstream-code.nix).
  # Everything that can be seen at evaluation time belongs here, not in an assertion, so that the
  # option isn't used instead of the system not building.
  upstreamChecks =
    import ../lib/upstream-check.nix {
      inherit lib;
      code = upstreamCode;
      pkgsRoot = pkgs.path;
      nixosRoot = "${modulesPath}/../..";
      texinfo = pkgs.buildPackages.texinfo;
      inherit (pkgs.buildPackages) glib libxml2;
      shared-mime-info = postBuildTools.sharedMimeInfo;
      runsInstallInfo = inUpstreamPostBuild postBuildTools.installInfoLoop;
      runsUpdateMimeDatabase = inUpstreamPostBuild postBuildTools.mimeUpdate;
    }
    ++ [
      {
        options = [ "buildEnv" ];
        changed =
          builtins.match upstreamBuildEnvCommand upstreamPath.drvAttrs.buildCommand or "" == null;
        what = "the build command of buildEnv";
      }
      {
        # The stamp records the directory upstream's script made, by its variable.
        options = [ "wrappers" ];
        changed =
          config.security.enableWrappers
          && !(
            upstreamWrappersScript != null
            && lib.hasInfix "wrapperDir=$(mktemp --directory" upstreamWrappersScript
            && lib.all (w: !w.enable || lib.hasInfix "\"$wrapperDir/${w.program}\"" upstreamWrappersScript) (
              lib.attrValues config.security.wrappers
            )
          );
        what = "the suid-sgid-wrappers script";
      }
      {
        # A field added upstream might refer to /etc again.
        options = [ "fewerDerivations" ];
        changed =
          overlay
          && !(
            lib.elem "etc_metadata_image" nixosInitBootspecFields
            && lib.all (f: lib.elem f upstreamCode.nixosInitBootspecFields) nixosInitBootspecFields
          );
        what = "the fields of nixos-init's bootspec extension (${toString nixosInitBootspecFields})";
      }
    ];
  inUpstreamPostBuild =
    snippet:
    lib.hasInfix (builtins.unsafeDiscardStringContext snippet) (
      builtins.unsafeDiscardStringContext upstreamPath.drvAttrs.postBuild
    );
  # The shape of upstream's build command for buildEnv, which we replace.
  upstreamBuildEnvCommand = builtins.unsafeDiscardStringContext "${pkgs.buildPackages.perl}/bin/perl -w ${builtins.storeDir}/[a-z0-9]{32}-builder.pl\neval \"\\$postBuild\"\n";
  # fewerDerivations with the overlay: the fields of nixos-init's bootspec extension upstream.
  nixosInitBootspecFields = lib.unique (
    lib.concatMap (
      d: lib.concatMap lib.attrNames (withoutConditions (d."org.nixos.nixos-init.v1" or { }))
    ) (definitionsOfOthers options.boot.bootspec.extensions)
  );

  # Per option, what this nixpkgs changed
  changesOf = option: map (c: c.what) (lib.filter (c: lib.elem option c.options && c.changed) upstreamChecks);
  wantedOptions = removeAttrs cfg [
    "allowUpstreamChanges"
    "failOnUpstreamChanges"
  ];
  # Whether to use each option: what the modules go by, instead of config.nixosBuildHelpers. An
  # option whose upstream code we don't know is off, and nixpkgs builds that part itself.
  enabled = lib.mapAttrs (
    option: wanted: wanted && (cfg.allowUpstreamChanges || changesOf option == [ ])
  ) wantedOptions;

  # With fewerDerivations, the activation script finds /etc through the toplevel at run time, so
  # that it doesn't depend on (and isn't rebuilt with) /etc. Resolved to the store paths
  # upstream's script uses, e.g. to compare with /run/current-system/etc.
  atActivation = {
    etc = ''$(readlink -f "$systemConfig/etc")'';
    image = ''$(readlink -f "$systemConfig/etc-metadata-image")'';
    basedir = ''$(readlink -f "$systemConfig/etc-basedir")'';
  };

  # The commands in system.path's postBuild that buildEnv replaces
  postBuildTools = rec {
    # documentation.nix's loop running install-info once per Info file (~1.7 ms each), and the same
    # in one process (src/install_info.rs, which runs install-info for what it doesn't reproduce).
    # Checked against upstream with upstream-code.nix.
    installInfo = "${pkgs.buildPackages.texinfo}/bin/install-info";
    # As it is in postBuild, indented within documentation.nix's `if`
    installInfoLoop = lib.concatStrings [
      "  for i in $out/share/info/*.info $out/share/info/*.info.gz; do\n"
      "      ${installInfo} $i $out/share/info/dir\n"
      "  done\n"
    ];
    installInfoAtOnce = "  ${exe} install-info ${installInfo} $out/share/info/dir $out/share/info/*.info $out/share/info/*.info.gz\n";

    # xdg/mime.nix's update-mime-database, and its port (src/update_mime_database.rs, which runs
    # it for what it doesn't reproduce). Checked against upstream with upstream-code.nix.
    sharedMimeInfo = pkgs.buildPackages.shared-mime-info;
    updateMimeDatabase = "${sharedMimeInfo}/bin/update-mime-database";
    mimeUpdate = "    XDG_DATA_DIRS=$out/share PKGSYSTEM_ENABLE_FSYNC=0 ${updateMimeDatabase} -V $out/share/mime > /dev/null\n";
    mimeUpdateByUs = "    XDG_DATA_DIRS=$out/share PKGSYSTEM_ENABLE_FSYNC=0 ${exe} update-mime-database ${updateMimeDatabase} ${sharedMimeInfo.version} $out/share/mime > /dev/null\n";
  };
in
{
  # An argument, so that the tests can replace it
  _module.args.nixosBuildHelpersUpstreamCode = lib.mkDefault (import ../upstream-code.nix);

  _module.args.nixosBuildHelpersCommon = {
    inherit
      nixos-build-helpers
      exe
      upstreamPath
      stdenvState
      upstreamBuild
      upstreamWrappersScript
      upstreamCode
      enabled
      changesOf
      wantedOptions
      overlay
      atActivation
      postBuildTools
      ;
  };
}
