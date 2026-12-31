# Differential tests: build each output with nixpkgs' builder and with ours, and compare.
#
# `checks` is what `nix flake check` runs. `matrix` additionally covers every combination of
# options on the featureful configuration (nix build .#tests.matrix, 96 systems), and `generated`
# random configurations (nix run .#generated).
{ pkgs, nixpkgs }:
let
  inherit (pkgs) lib;
  fixtures = pkgs.callPackage ./fixtures.nix { };
  configs = import ./configs.nix { inherit fixtures; };
  compare = "${lib.getExe pkgs.python3} ${./compare-trees.py}";
  builderOptions = {
    etc = false;
    etcOverlay = false;
    systemdUnits = false;
    buildEnv = false;
    fewerDerivations = false;
    toplevel = false;
  };
  noOptions = builderOptions // {
    fixDependencies = false;
  };

  mkSystem =
    {
      config,
      overlay,
      options,
    }:
    nixpkgs.lib.nixosSystem {
      specialArgs = { inherit overlay; };
      modules = [
        config
        ../module.nix
        {
          nixpkgs.pkgs = pkgs;
          # An option that falls back to nixpkgs would be compared with itself
          nixosBuildHelpers = noOptions // { failOnUpstreamChanges = true; } // options;
        }
      ];
    };

  # The same system built by nixpkgs. fixDependencies changes what's built, not how, so it's kept.
  referenceOf =
    system:
    (system.extendModules {
      modules = [
        { nixosBuildHelpers = lib.mkForce (system.config.nixosBuildHelpers // builderOptions); }
      ];
    }).config;

  composefsDump =
    image:
    pkgs.runCommand "etc-dump" {
      nativeBuildInputs = [ pkgs.composefs ];
    } "composefs-info dump ${image} > $out";

  # The outputs our builders replace, plus their inputs as built by our other builders.
  components =
    c:
    let
      etc = c.environment.etc;
      fewer = c.nixosBuildHelpers.fewerDerivations;
      units = {
        system-units = etc."systemd/system".source;
        user-units = etc."systemd/user".source;
        initrd-units = c.boot.initrd.systemd.contents."/etc/systemd/system".source or null;
        nspawn-units = etc."systemd/nspawn".source or null;
      };
    in
    lib.filterAttrs (_: v: v.drv != null) (
      lib.mapAttrs (_: drv: {
        inherit drv;
        inputs = [
          "buildEnv"
          "fewerDerivations"
        ];
        # Units link the same files, but from one output instead of a derivation each.
        deref = fewer && c.nixosBuildHelpers.systemdUnits;
      }) units
      // {
        system-path = {
          drv = c.system.path;
          inputs = [ ];
        };
        etc = {
          drv = c.system.build.etc;
          inputs = [
            "systemdUnits"
            "buildEnv"
            "fewerDerivations"
          ];
        };
        etc-metadata = {
          drv = if c.system.etc.overlay.enable then composefsDump c.system.build.etcMetadataImage else null;
          inputs = [
            "systemdUnits"
            "buildEnv"
            "fewerDerivations"
          ];
        };
        # Everything else, e.g. the activation script and $out/etc, which switch-to-configuration reads
        toplevel = {
          drv = c.system.build.toplevel;
          # extra-dependencies contains nixos-build-helpers, for offline rebuilds. fewerDerivations
          # adds links for the activation script to find /etc, which upstream has in the script.
          ignore = [
            "extra-dependencies"
          ]
          ++ lib.optionals fewer [
            "etc-metadata-image"
            "etc-basedir"
          ];
          subst = lib.optionals fewer [
            [
              ''$(readlink -f "$systemConfig/etc")''
              "/nix/store/<hash>-etc/etc"
            ]
            [
              ''$(readlink -f "$systemConfig/etc-metadata-image")''
              "/nix/store/<hash>-etc-metadata.erofs"
            ]
            [
              ''$(readlink -f "$systemConfig/etc-basedir")''
              "/nix/store/<hash>-etc-lowerdir"
            ]
          ];
          inputs = lib.attrNames builderOptions;
        };
      }
    );

  compareSystems =
    name: system:
    let
      test = system.config;
      ref = referenceOf system;
      opts = test.nixosBuildHelpers;
      refComponents = components ref;
      lines = lib.mapAttrsToList (
        component:
        {
          drv,
          inputs,
          ignore ? [ ],
          subst ? [ ],
          deref ? false,
        }:
        let
          normalize = lib.any (o: opts.${o}) inputs;
          flags =
            lib.optional normalize "--normalize"
            ++ lib.optional deref "--deref"
            ++ lib.concatMap (i: [
              "--ignore"
              i
            ]) ignore
            ++ lib.concatMap (fromTo: [
              "--subst"
              (lib.escapeShellArg (lib.concatStringsSep "=" fromTo))
            ]) subst;
        in
        ''
          echo "== ${component}${lib.optionalString normalize " (store hashes normalized)"}"
          ${compare} ${toString flags} ${refComponents.${component}.drv} ${drv} || failed=1
        ''
      ) (components test);
    in
    pkgs.runCommand "test-${name}" { } ''
      failed=0
      ${lib.concatStrings lines}
      ${lib.optionalString opts.etcOverlay ''
        ${lib.optionalString (!opts.systemdUnits && !opts.buildEnv && !opts.fewerDerivations) ''
          echo "== etc-metadata.erofs (bytes)"
          cmp ${ref.system.build.etcMetadataImage} ${test.system.build.etcMetadataImage} || failed=1
        ''}
      ''}
      [ $failed = 0 ] && touch $out
    '';

  mkTest =
    config: overlay: options:
    compareSystems
      "${config}${lib.optionalString overlay "-overlay"}-${
        lib.concatStringsSep "-" (lib.attrNames (lib.filterAttrs (_: v: v) options))
      }"
      (mkSystem {
        config = configs.${config};
        inherit overlay options;
      });

  all = {
    toplevel = true;
    fewerDerivations = true;
    systemdUnits = true;
    buildEnv = true;
    fixDependencies = true;
  };

  # fixDependencies changes /etc by design. Check that it only changes what it should.
  fixDependencies =
    let
      # Modules that refer to system.path at run time
      users = {
        security.polkit.enable = true;
        services.accounts-daemon.enable = true;
        # Any other module gets the real one, e.g. to read it while building
        imports = [
          (
            { config, pkgs, ... }:
            {
              # As in GNOME's module, which would add all of GNOME
              environment.sessionVariables.NAUTILUS_4_EXTENSION_DIR = "${config.system.path}/lib/nautilus/extensions-4";
              environment.etc.nbh-reads-system-path.source = pkgs.runCommand "nbh-reads-system-path" { } ''
                [ -e ${config.system.path}/bin/bash ]
                ls ${config.system.path}/bin > $out
              '';
            }
          )
        ];
      };
      mk =
        options:
        mkSystem {
          config = {
            imports = [
              configs.featureful
              users
            ];
          };
          overlay = false;
          inherit options;
        };
      test = mk { fixDependencies = true; };
      withoutGnome = mkSystem {
        config = configs.minimal;
        overlay = false;
        options.fixDependencies = true;
      };
      # What fixDependencies adds on purpose (tests/fix-dependencies-vm.nix tests it)
      ref = (mk { }).extendModules { modules = [ ../lib/reload-for-packages.nix ]; };
      c = test.config;
      sw = "/run/current-system/sw";
      expectedDbus = map (
        p: if p == ref.config.system.path then sw else toString p
      ) ref.config.services.dbus.packages;
      # Everything else must be upstream's, with system.path replaced by ${sw}: a module that reads
      # system.path at build time and quietly skips what it can't find would show up here.
      refComponents = components ref.config;
      compareWithUpstream = lib.concatStrings (
        lib.mapAttrsToList (name: { drv, ... }: ''
          echo "== ${name} (vs upstream, files behind store links compared)"
          ${compare} --normalize --deref --ignore sw --ignore extra-dependencies \
            --subst-ref '/nix/store/<hash>-system-path=${sw}' \
            ${refComponents.${name}.drv} ${drv} || failed=1
        '') (removeAttrs (components c) [ "system-path" ])
      );
      check = msg: cond: lib.optionalString (!cond) "echo ${lib.escapeShellArg "FAIL: ${msg}"}; failed=1\n";
    in
    pkgs.runCommand "test-fix-dependencies" { } ''
      failed=0
      ${check "system.path is upstream's" (c.system.path.drvPath == ref.config.system.path.drvPath)}
      ${check "other modules get the real system.path" (
        c.environment.etc.nbh-reads-system-path.source.drvPath
        == ref.config.environment.etc.nbh-reads-system-path.source.drvPath
      )}
      [ -s ${c.environment.etc.nbh-reads-system-path.source} ]
      ${check "dbus packages are upstream's with system.path replaced" (
        map toString c.services.dbus.packages == expectedDbus
      )}
      ${check "dbus packages that aren't in systemPackages are kept" (
        lib.elem fixtures.dbusOnly c.services.dbus.packages
      )}
      ${check "terminfo points at ${sw}" (c.environment.etc.terminfo.source == "${sw}/share/terminfo")}
      ${check "polkit's triggers are upstream's with system.path replaced" (
        lib.all
          (
            triggers:
            map toString c.systemd.services.polkit.${triggers}
            == map (
              v: if toString v == toString ref.config.system.path then sw else toString v
            ) ref.config.systemd.services.polkit.${triggers}
          )
          [
            "restartTriggers"
            "reloadTriggers"
          ]
      )}
      ${check "Nautilus finds extensions through ${sw}" (
        c.environment.sessionVariables.NAUTILUS_4_EXTENSION_DIR == "${sw}/lib/nautilus/extensions-4"
      )}
      ${check "a system without GNOME doesn't get its variable" (
        !(withoutGnome.config.environment.sessionVariables ? NAUTILUS_4_EXTENSION_DIR)
      )}
      ${check "accounts-daemon finds its interfaces through ${sw}" (
        c.systemd.services.accounts-daemon.environment.XDG_DATA_DIRS == "${sw}/share"
      )}
      [[ $(readlink ${c.system.build.toplevel}/sw) == ${ref.config.system.path} ]] \
        || { echo "FAIL: the toplevel's sw is upstream's system.path"; failed=1; }
      ${compareWithUpstream}
      [ $failed = 0 ] && touch $out
    '';

  checks = {
    featureful-etc = mkTest "featureful" false { etc = true; };
    featureful-etcOverlay = mkTest "featureful" true { etcOverlay = true; };
    featureful-systemdUnits = mkTest "featureful" false { systemdUnits = true; };
    featureful-buildEnv = mkTest "featureful" false { buildEnv = true; };
    featureful-fixDependencies = mkTest "featureful" false { fixDependencies = true; };
    featureful-fewerDerivations = mkTest "featureful" false { fewerDerivations = true; };
    featureful-overlay-fewerDerivations = mkTest "featureful" true { fewerDerivations = true; };
    featureful-fewerDerivations-systemdUnits = mkTest "featureful" false {
      fewerDerivations = true;
      systemdUnits = true;
    };
    featureful-toplevel = mkTest "featureful" false { toplevel = true; };
    featureful-all = mkTest "featureful" false (all // { etc = true; });
    featureful-overlay-all = mkTest "featureful" true (all // { etcOverlay = true; });
    minimal-all = mkTest "minimal" false (all // { etc = true; });
    minimal-overlay-all = mkTest "minimal" true (all // { etcOverlay = true; });
    fix-dependencies = fixDependencies;
    build-env = pkgs.callPackage ./build-env.nix { inherit fixtures compare; };
    units =
      let
        system =
          systemdUnits:
          (mkSystem {
            config = configs.minimal;
            overlay = false;
            options = { inherit systemdUnits; };
          });
      in
      pkgs.callPackage ./units.nix {
        inherit compare;
        reference = system false;
        ours = system true;
      };
    # The same on random package trees, in 4 processes
    build-env-fuzz = pkgs.runCommand "test-build-env-fuzz" { } ''
      for seed in 1 2 3 4; do
        TEST_SEED=$seed ${lib.getExe pkgs.python3} ${./build-env-fuzz.py} ${pkgs.buildPackages.perl}/bin/perl \
          ${pkgs.path}/pkgs/build-support/buildenv/builder.pl ${lib.getExe (pkgs.callPackage ../package.nix { })} 500 &
        pids+=($!)
      done
      for pid in "''${pids[@]}"; do wait $pid; done
      touch $out
    '';
    generated-0 = generated.seed-0;
    generated-1 = generated.seed-1;
    # buildEnv's update-mime-database, on the package files of the featureful system and
    # generated ones
    update-mime-database =
      let
        corpus =
          (mkSystem {
            config = configs.featureful;
            overlay = false;
            options = { };
          }).config.system.path;
        smi = pkgs.buildPackages.shared-mime-info;
      in
      pkgs.runCommand "test-update-mime-database" { } ''
        ${lib.getExe pkgs.python3} ${./update-mime-database.py} ${smi}/bin/update-mime-database ${smi.version} \
          ${lib.getExe (pkgs.callPackage ../package.nix { })} ${corpus}/share/mime/packages 400
        touch $out
      '';
    # buildEnv's install-info, on the Info files of the featureful system and generated ones
    install-info =
      let
        corpus =
          (mkSystem {
            config = configs.featureful;
            overlay = false;
            options = { };
          }).config.system.path;
      in
      pkgs.runCommand "test-install-info" { } ''
        ${lib.getExe pkgs.python3} ${./install-info.py} ${pkgs.buildPackages.texinfo}/bin/install-info \
          ${lib.getExe (pkgs.callPackage ../package.nix { })} ${corpus}/share/info 400
        touch $out
      '';
    upstream = pkgs.callPackage ./upstream.nix { };
    stdenv-state = pkgs.callPackage ./stdenv-state.nix { };
    fallback = import ./fallback.nix {
      inherit lib pkgs nixpkgs mkSystem;
      config = configs.minimal;
    };
    vm = pkgs.callPackage ./vm.nix { overlay = false; };
    vm-overlay = pkgs.callPackage ./vm.nix { overlay = true; };
    vm-reload = pkgs.callPackage ./vm-reload.nix { };
    fix-dependencies-vm-dbus = pkgs.callPackage ./fix-dependencies-vm.nix { implementation = "dbus"; };
    fix-dependencies-vm-broker = pkgs.callPackage ./fix-dependencies-vm.nix { implementation = "broker"; };
    systemd-boot = pkgs.callPackage ./systemd-boot.nix { };
  };

  # Random configurations (./generated.nix), `seed-<n>`: 96 seeds in a row have every combination
  # of options. Each takes up to 1.5 GiB to evaluate, so tests/generated.py builds many of them with a
  # few nix processes.
  generated =
    let
      inherit (import ./generated.nix { inherit lib pkgs fixtures; }) generate;
    in
    lib.genAttrs' (lib.range 0 9999) (
      seed: lib.nameValuePair "seed-${toString seed}" (compareSystems "generated-${toString seed}" (mkSystem (generate seed)))
    );

  # Every combination of options (etc and etcOverlay are exclusive).
  matrix =
    let
      bools = [
        false
        true
      ];
      combos = lib.cartesianProduct {
        etcMode = [
          null
          "etc"
          "etcOverlay"
        ];
        systemdUnits = bools;
        buildEnv = bools;
        fixDependencies = bools;
        fewerDerivations = bools;
        toplevel = bools;
      };
    in
    pkgs.linkFarm "test-matrix" (
      map (
        { etcMode, ... }@o:
        let
          drv = mkTest "featureful" (etcMode == "etcOverlay") (
            removeAttrs o [ "etcMode" ] // lib.optionalAttrs (etcMode != null) { ${etcMode} = true; }
          );
        in
        {
          inherit (drv) name;
          path = drv;
        }
      ) combos
    );
in
{
  inherit checks matrix generated mkSystem;
}
