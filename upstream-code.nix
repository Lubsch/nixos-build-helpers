# Code in nixpkgs that nixos-build-helpers reimplements or relies on, by the options that do.
#
# `known` lists the SHA-256 of every reviewed version of a piece of code, for which our output is
# nixpkgs'. A nixpkgs is supported by an option if it has a known version of each of its pieces.
#
# Checked twice:
# - by the module, at evaluation time, for the enabled options, against the nixpkgs the system is
#   built with (lib/upstream-check.nix, in Nix). An option with an unknown piece isn't used.
# - by tests/upstream.nix against this flake's nixpkgs (with sed and grep, which also checks the
#   module's implementation)
#
# On a change: review it, port it (with a test) if needed, then add the hash.
{
  # Whole files (`range = null`) or the lines from one matching `range.from` to the next one
  # matching `range.to`, both included (sed -E -n '/^from$/,/^to$/p'). Patterns are POSIX extended
  # regular expressions matching a whole line.
  reimplemented = [
    {
      options = [ "buildEnv" ];
      file = "pkgs/build-support/buildenv/builder.pl";
      range = null;
      known = [ "71e762e76f4efc9178dc2048e3e418811f3cb521e9e80321eb36f9091623eb82" ];
    }
    {
      options = [ "etcOverlay" ];
      file = "nixos/modules/system/etc/build-composefs-dump.py";
      range = null;
      known = [ "440c68d7363f2e9be32d3860ef1c48049722108ac8cffb97662944d06cb50c71" ];
    }
    {
      options = [ "systemdUnits" ];
      file = "nixos/lib/systemd-lib.nix";
      range = {
        from = "  generateUnits =.*";
        to = "  makeJobScript =.*";
      };
      known = [
        "04ab63fd88682f36f4c81b78dbe7c0d98ddcc50ae53cba3454e60230d66af74f"
        "c8f942796bd7cd072bf5ea8e47afdc7cd0463225c8c32bfb49d9be429df77aa8" # 2026-12-21: quotes the upstream units, which we get as lists
      ];
    }
    {
      options = [
        "etc"
        "etcOverlay"
      ];
      file = "nixos/modules/system/etc/etc.nix";
      range = {
        from = "  etc =";
        to = "  etcHardlinks =.*";
      };
      known = [ "482d461bba6a0a21e513228fefff11ebc6afcd014bcf6842fa253842600e78f1" ];
    }
    {
      # The activation commands of the /etc overlay, in which it replaces the paths of /etc
      options = [ "fewerDerivations" ];
      file = "nixos/modules/system/etc/etc.nix";
      range = {
        from = "    system.build.etcActivationCommands =";
        to = "    system.build.etcBasedir =.*";
      };
      known = [ "816704c001f3e7da6ff031e96115af7330cf5b572c97094147d7cc6753bbe828" ];
    }
    {
      # The toplevel's derivation: a buildCommand, structured attributes and no inputs
      options = [ "toplevel" ];
      file = "nixos/modules/system/activation/top-level.nix";
      range = {
        from = "  baseSystem = pkgs\\.stdenvNoCC\\.mkDerivation \\(";
        to = "  \\);";
      };
      known = [ "d7d0a0038bbce8587e92a33f38fecf4db2934ff7d99cc5c89ec30cc4458e377c" ];
    }
    {
      # The install-info loop that buildEnv runs in one process (src/install_info.rs)
      options = [ "buildEnv" ];
      file = "nixos/modules/misc/documentation.nix";
      range = {
        from = "      environment.extraSetup = ''";
        to = "      '';";
      };
      known = [ "74c53ba43fc937f5a905a063f73111b27e6220dd66812aef747b193f1218a7af" ];
    }
    {
      # The update-mime-database that buildEnv runs ported (src/update_mime_database.rs)
      options = [ "buildEnv" ];
      file = "nixos/modules/config/xdg/mime.nix";
      range = {
        from = "    environment.extraSetup = ''";
        to = "    '';";
      };
      known = [ "fff446e4860c9d9107dd31c2e1b04ea3f3945470aa89f62859b6910e2bcfc1fe" ];
    }
    {
      # patches/switch-to-configuration.patch applies to it
      options = [ "switchToConfiguration" ];
      file = "pkgs/by-name/sw/switch-to-configuration-ng/src/main.rs";
      range = null;
      known = [
        "b13d2db0ba7a98fc069fa0cb94a02c2096f0964af9a02ddbe0a1ad3f3a2be8a3"
        "76064c03b66cfed089c8eae75a37685f28932605619ad9d0084602bcdce7e52e" # 2026-12: loaded_from, which has its own patch for the FragmentPaths
      ];
    }
    {
      # patches/systemd-boot-builder.patch applies to it
      options = [ "systemdBoot" ];
      file = "nixos/modules/system/boot/loader/systemd-boot/systemd-boot-builder.py";
      range = null;
      known = [
        "d4f845ab2243b2780711e832c7ca1e5341b8c898a67df7852b576d92f4c1f8d5"
        "6cf96685f9d49e950674ab1a503a8e83cd7f8f2df68932639b29ba486c809544" # 2026-12: entry titles
        "d77dca02cd220720cc07ea5fe3fd7766b5d00f76618fc865d312a2af36373211" # 2026-12: also no machine-id, the ESP's path as a parameter of bootctl's update; nothing we patch
      ];
    }
  ];

  # buildEnv, when system.path runs update-mime-database (xdg.mime):
  # src/update_mime_database.rs is a port of update-mime-database.cpp of these
  # versions (2.4 and 2.5.1 differ only in their version), unpatched, and of what it uses of
  # glib's hash table (src/ghash.rs) and libxml2 (src/mime_xml.rs), in the versions it was
  # compared with.
  sharedMimeInfo = {
    versions = [
      "2.4"
      "2.5.1"
    ];
    patches = [ ];
    glib = [
      "2.88.1"
      "2.90.0"
      "2.90.1"
    ];
    libxml2 = [
      "2.15.3"
      "2.15.4"
    ];
  };

  # buildEnv, when system.path runs install-info (documentation.info): src/install_info.rs is a
  # port of install-info.c of these texinfo versions, unpatched
  texinfo = {
    versions = [ "7.2" "7.3" ];
    patches = [ ];
  };

  # etcOverlay: must match INLINE_CONTENT_MAX in src/build_composefs_dump.rs
  etcInlineContentMax = {
    file = "nixos/modules/system/etc/etc.nix";
    text = "etcInlineContentMax = 4096;";
  };

  # fixDependencies: the lines mentioning system.path (grep -H 'system\.path\b', sorted bytewise),
  # in these files. A use that reads system.path at build time would break with
  # /run/current-system/sw, one in e.g. restartTriggers changes behaviour (see docs/design.md).
  # tests/upstream.nix also searches all of nixos/modules for new files.
  systemPathUses = {
    files = [
      "nixos/modules/config/system-path.nix"
      "nixos/modules/config/terminfo.nix"
      "nixos/modules/config/users-groups.nix"
      "nixos/modules/security/polkit.nix"
      "nixos/modules/services/desktop-managers/gnome.nix"
      "nixos/modules/services/desktops/accountsservice.nix"
      "nixos/modules/services/scheduling/cron.nix"
      "nixos/modules/services/scheduling/fcron.nix"
      "nixos/modules/services/security/paretosecurity.nix"
      "nixos/modules/services/system/dbus.nix"
      "nixos/modules/services/x11/desktop-managers/enlightenment.nix"
      "nixos/modules/services/x11/desktop-managers/lxqt.nix"
      "nixos/modules/system/activation/top-level.nix"
    ];
    known = [
      "c9f971379eb21bf89f1ddcd038c97ac2096e71f3a51c647dd48a11a43b7096ae"
      "213c3476220b9d19c51832a8859a00116483db3f5b87d73db574fc47cd87b522" # 2026-12: polkit's restartTriggers over several lines
    ];
  };

  # fewerDerivations with the /etc overlay: the fields of nixos-init's bootspec extension. Two refer
  # to /etc, which the toplevel's builder adds instead; a new one might refer to it too.
  nixosInitBootspecFields = [
    "env_binary"
    "etc_basedir"
    "etc_metadata_image"
    "firmware"
    "modprobe_binary"
    "nix_store_mount_opts"
    "sh_binary"
  ];
}
