# For channel-versions.py: what lib/upstream-check.nix says about many versions of nixpkgs, given
# only the files it reads. `releases` is a JSON file: [ { name, root } ].
{ lib, releases }:
let
  code = import ../upstream-code.nix;
  check =
    { root, ... }:
    import ../lib/upstream-check.nix {
      inherit lib code;
      pkgsRoot = /. + root;
      nixosRoot = /. + root;
    };
in
map (r: {
  inherit (r) name;
  pieces = map (p: {
    inherit (p) options changed what;
    hash = p.hash or null;
  }) (check r);
}) (lib.importJSON releases)
