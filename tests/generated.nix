# Random NixOS configurations, by seed: which entries of /etc, units, packages and modules a system
# has, and how it's combined with nixos-build-helpers' options. The same seed always gives the
# same system. Everything here must be a configuration nixpkgs accepts.
{
  lib,
  pkgs,
  fixtures,
}:
let
  # Every combination of options (etc and etcOverlay are exclusive)
  combinations = lib.cartesianProduct {
    etcMode = [
      null
      "etc"
      "etcOverlay"
    ];
    systemdUnits = [ false true ];
    buildEnv = [ false true ];
    fixDependencies = [ false true ];
    fewerDerivations = [ false true ];
    toplevel = [ false true ];
  };
in
{
  inherit combinations;

  generate =
    seed:
    let
      # Random choices, each by its own key: adding one doesn't change the others.
      number = key: max: lib.mod (lib.fromHexString (lib.substring 0 12 (builtins.hashString "sha256" "${toString seed}/${key}"))) max;
      pick = key: list: lib.elemAt list (number key (lib.length list));
      chance = key: percent: number key 100 < percent;
      subset = key: percent: lib.filter (x: chance "${key}/${x}" percent);

      # 7 and 96 are coprime: any 96 seeds in a row cover every combination.
      combination = lib.elemAt combinations (lib.mod (seed * 7) (lib.length combinations));
      inherit (combination) etcMode;
      # (etc with the overlay, but without etcOverlay, is what etcOverlay falls back to.)
      overlay = etcMode == "etcOverlay" || chance "overlay" 50;

      etcEntry =
        i:
        let
          key = "etc/${toString i}";
          kind = pick "${key}/kind" [ "text" "text" "text" "store" "file" "directory" "glob" ];
          copied = {
            mode = pick "${key}/mode" [ "0644" "0600" "440" "0755" "4755" ];
          }
          // pick "${key}/owner" [
            { }
            { user = "nobody"; group = "nogroup"; }
            { uid = 1234; gid = 5678; }
          ];
          text = pick "${key}/text" [
            ""
            "-"
            "plain\n"
            "a b=c\\d\te\rf\nü €\n"
            "\\x41 #!/bin/sh\n\n"
            (lib.fixedWidthString (4094 + number "${key}/size" 5) "x" "") # around the inline limit
            (lib.fixedWidthString 9000 "long\n" "")
          ];
        in
        # Directories of several entries, but never an entry inside of another one. nixpkgs can't
        # build the overlay's image with a space in a name.
        lib.nameValuePair (lib.replaceStrings [ " " ] [ (if overlay then "@" else " ") ] "nbh/${pick "${key}/dir" [ "" "a/" "a/b/" "ü ü/" ]}${toString i}${pick "${key}/name" [ "" ".conf" " x" "=y" ".hidden" ]}") (
          {
            text = { inherit text; };
            store.text = "${pkgs.hello}/bin/hello ${text}";
            file.source = "${fixtures.a}/share/x/file1";
            directory.source = "${fixtures.dotfiles}/d";
            glob.source = "${fixtures.dotfiles}/d/*";
          }.${kind}
          // lib.optionalAttrs (lib.elem kind [ "text" "store" "file" ]) (
            pick "${key}/how" [ { } { } copied { mode = "direct-symlink"; } ]
          )
        );

      # Some of systemd's, of fixtures.unitsA, and new ones
      unitNames = [ "nbh-pkg" "systemd-journald" "getty@" "nbh-0" "nbh-1" "nbh-2" "nbh-at@" "nbh-esc\\x2dape" ];
      targets = [ "multi-user.target" "nbh-etc.target" "nbh-pkg.target" "sysinit.target" "nbh-new.target" ];
      service = scope: name: {
        inherit name;
        value =
          let
            key = "${scope}/${name}";
          in
          {
            enable = !chance "${key}/disabled" 15;
            serviceConfig.Environment = pick "${key}/environment" [ "X=1" "\"X=a b\" Y=%i" "X=ü" ];
            wantedBy = subset "${key}/wantedBy" 25 targets;
            requiredBy = subset "${key}/requiredBy" 15 targets;
            upheldBy = subset "${key}/upheldBy" 15 targets;
          }
          // lib.optionalAttrs (chance "${key}/dropin" 20) { overrideStrategy = "asDropin"; }
          // lib.optionalAttrs (lib.hasPrefix "nbh-" name && chance "${key}/script" 40) { script = "echo ${name}"; }
          // lib.optionalAttrs (chance "${key}/alias" 20 && !lib.hasInfix "@" name) { aliases = [ "nbh-alias-${name}.service" ]; };
      };

      packages = lib.concatMap (
        i:
        let
          p = lib.elemAt fixtures.buildEnvPaths i;
        in
        lib.optional (chance "package/${toString i}" 60) (
          pick "priority/${toString i}" [ p p p (lib.lowPrio p) (lib.hiPrio p) ]
        )
      ) (lib.range 0 (lib.length fixtures.buildEnvPaths - 1));

      # Modules that contribute to what we replace in their own way
      modules = {
        polkit.security.polkit.enable = true;
        accounts.services.accounts-daemon.enable = true;
        cron.services.cron = {
          enable = true;
          systemCronJobs = [ "* * * * * root true" ];
        };
        nginx.services.nginx.enable = true;
        openssh.services.openssh.enable = true;
        networkd = {
          networking.useNetworkd = true;
          networking.useDHCP = false;
        };
        container.containers.nbh.config.system.stateVersion = "26.05";
        nspawn.systemd.nspawn.nbh.execConfig.Boot = true;
        initrd.boot.initrd.systemd.services.nbh-initrd = {
          script = "true";
          wantedBy = [ "initrd.target" ];
        };
        noInfo.documentation.info.enable = false;
        noDocumentation.documentation.enable = false;
        mime.xdg.mime.enable = true;
        noMime.xdg.mime.enable = lib.mkForce false;
        terminfo.environment.enableAllTerminfo = true;
        dbus.services.dbus.packages = [ fixtures.dbusOnly ];
      };
    in
    {
      inherit overlay;
      options = removeAttrs combination [ "etcMode" ] // lib.optionalAttrs (etcMode != null) { ${etcMode} = true; };
      config = {
        fileSystems."/".fsType = "tmpfs";
        boot.loader.grub.devices = [ "/dev/sda" ];
        system.stateVersion = "26.05";
        system.etc.overlay.enable = overlay;
        services.userborn.enable = lib.mkIf overlay true;

        imports = map (m: modules.${m}) (subset "module" 25 (lib.attrNames modules));
        environment = {
          etc = lib.listToAttrs (lib.genList etcEntry (number "etc" 25));
          systemPackages = packages;
          pathsToLink = subset "pathsToLink" 30 [ "/share/x" "/share/common" "/share" "/lib/perl5" "/nonexistent/dir" ];
          extraOutputsToInstall = subset "outputs" 40 [ "man" "dev" ];
          extraSetup = lib.mkIf (chance "extraSetup" 30) "echo extra > $out/nbh-extra-setup";
        };
        systemd = {
          packages = lib.optional (chance "unitsA" 60) fixtures.unitsA ++ lib.optional (chance "unitsB" 40) fixtures.unitsB;
          services = lib.listToAttrs (map (service "system") (subset "system" 40 unitNames));
          user.services = lib.listToAttrs (map (service "user") (subset "user" 25 unitNames));
          targets = lib.genAttrs (subset "targets" 30 [ "nbh-new" "multi-user" ]) (_: { wants = [ "nbh-0.service" ]; });
        };
      };
    };
}
