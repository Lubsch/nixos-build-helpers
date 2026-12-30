# What several of the options' modules use, as the module argument `nixosBuildHelpersCommon`.
{
  config,
  lib,
  pkgs,
  modulesPath,
  extendModules,
  nixosBuildHelpersUpstreamCode,
  ...
}:
let
  cfg = config.nixosBuildHelpers;
  nixos-build-helpers = pkgs.buildPackages.callPackage ../package.nix { };
  exe = lib.getExe nixos-build-helpers;

  # This system without any of our overrides. It shares `pkgs`, so evaluating values from it is
  # cheap. Wrapping upstream's values instead of copying their definitions keeps us in sync with
  # nixpkgs, e.g. system.path's postBuild or modules adding to services.dbus.packages.
  upstreamSystem = extendModules {
    modules = [
      # Stronger than mkForce, so that this also works on variants that mkForce our options.
      (lib.mkOverride 1 {
        nixosBuildHelpers = lib.mapAttrs (_: _: false) cfg;
        nixpkgs.pkgs = pkgs;
      })
    ];
  };
  upstream = upstreamSystem.config;

  upstreamCode = nixosBuildHelpersUpstreamCode;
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
          builtins.match upstreamBuildEnvCommand upstream.system.path.drvAttrs.buildCommand or "" == null;
        what = "the build command of buildEnv";
      }
      {
        # The stamp records the directory upstream's script made, by its variable.
        options = [ "wrappers" ];
        changed =
          upstream.systemd.services ? suid-sgid-wrappers
          && !(
            lib.hasInfix "wrapperDir=$(mktemp --directory" upstreamWrappersScript
            && lib.all (w: !w.enable || lib.hasInfix "\"$wrapperDir/${w.program}\"" upstreamWrappersScript) (
              lib.attrValues upstream.security.wrappers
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
      {
        # The image is all that the remount needs (e.g. nixpkgs#533343 removes the comparison).
        options = [ "fewerDerivations" ];
        changed = overlay && !lib.hasInfix overlayActivation.placeholders.image overlayActivation.commands;
        what = "the activation commands of the /etc overlay";
      }
    ];
  inUpstreamPostBuild =
    snippet:
    lib.hasInfix (builtins.unsafeDiscardStringContext snippet) (
      builtins.unsafeDiscardStringContext upstream.system.path.drvAttrs.postBuild
    );
  # The shape of upstream's build command for buildEnv, which we replace.
  upstreamBuildEnvCommand = builtins.unsafeDiscardStringContext "${pkgs.buildPackages.perl}/bin/perl -w ${builtins.storeDir}/[a-z0-9]{32}-builder.pl\neval \"\\$postBuild\"\n";
  upstreamWrappersScript = upstream.systemd.services.suid-sgid-wrappers.script;
  # fewerDerivations with the overlay: the fields of nixos-init's bootspec extension upstream.
  nixosInitBootspecFields = lib.attrNames (
    upstream.boot.bootspec.extensions."org.nixos.nixos-init.v1" or { }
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

  # Upstream's overlay activation snippet, with placeholders for the paths of /etc. Taken from the
  # system without our options, so that neither upstream's /etc (all its builders) has to be
  # evaluated, nor the snippet copied.
  overlayActivation = rec {
    placeholders = {
      etc = "@nixosBuildHelpers-etc@";
      image = "@nixosBuildHelpers-etc-metadata-image@";
      basedir = "@nixosBuildHelpers-etc-basedir@";
    };
    commands =
      (upstreamSystem.extendModules {
        modules = [
          {
            system.build = {
              etc = lib.mkForce { outPath = placeholders.etc; };
              etcMetadataImage = lib.mkForce placeholders.image;
              etcBasedir = lib.mkForce placeholders.basedir;
            };
          }
        ];
      }).config.system.build.etcActivationCommands;
  };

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
      upstream
      upstreamCode
      enabled
      changesOf
      wantedOptions
      overlay
      overlayActivation
      atActivation
      postBuildTools
      ;
  };
}
