# nixos-build-helpers of this checkout ("current") or of git revision `previousRev` ("previous"),
# or the nixpkgs programs it stands in for ("tools"). `debug` keeps the debug info, for profilers:
# the code is the same.
{
  variant,
  previousRev ? null,
  debug ? false,
}:
let
  repo = toString ../.;
  pkgs = (builtins.getFlake repo).inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
  src =
    if variant == "previous" then
      builtins.fetchGit {
        url = repo;
        rev = previousRev;
      }
    else
      ../.;
  package = pkgs.callPackage (src + "/package.nix") { };
in
if variant == "tools" then
  pkgs.symlinkJoin {
    name = "replaced-tools";
    paths = [
      pkgs.texinfo
      pkgs.shared-mime-info
    ];
    passthru.smiVersion = pkgs.shared-mime-info.version;
  }
else if debug then
  package.overrideAttrs {
    env.CARGO_PROFILE_RELEASE_DEBUG = "true";
    dontStrip = true;
  }
else
  package
