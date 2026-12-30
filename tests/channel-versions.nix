# For channel-versions.py: what lib/upstream-check.nix says about many versions of nixpkgs, given
# only the files it reads. `releases` is a JSON file: [ { name, root, versions } ].
{ lib, releases }:
let
  code = import ../upstream-code.nix;
  check =
    { root, versions, ... }:
    import ../lib/upstream-check.nix {
      inherit lib code;
      pkgsRoot = /. + root;
      nixosRoot = /. + root;
      texinfo.version = versions.texinfo;
      glib.version = versions.glib;
      libxml2.version = versions.libxml2;
      shared-mime-info.version = versions.shared-mime-info;
      runsInstallInfo = true;
      runsUpdateMimeDatabase = true;
    };
in
map (r: {
  inherit (r) name;
  pieces = map (p: {
    inherit (p) options changed what;
    hash = p.hash or null;
  }) (check r);
}) (lib.importJSON releases)
