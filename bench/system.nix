# A NixOS system to benchmark.
#
#   config:   name of a configuration in tests/configs.nix or bench/configs, or
#   flake + name: a nixosConfigurations.<name> of another flake (whose own nixos-build-helpers
#             module, if any, is replaced)
#   variant:  "upstream", "current" (this checkout) or "previous" (git revision `previousRev`)
#   options:  nixosBuildHelpers options (ignored for "upstream")
#   scenario: a change applied on top, made unique by `salt` so that it's rebuilt every run
{
  config ? null,
  flake ? null,
  name ? null,
  overlay ? false,
  variant,
  options ? { },
  scenario ? null,
  salt ? "",
  previousRev ? null,
}@args:
let
  variantOptions = args.options or { };
  repo = toString ../.;
  # By git if possible: getFlake with a path copies everything to the store on every evaluation, also
  # ignored files (target/).
  getFlake =
    f: builtins.getFlake (if builtins.substring 0 1 f == "/" && builtins.pathExists (f + "/.git") then "git+file://${f}" else f);
  self = getFlake repo;
  inherit (self.inputs.nixpkgs) lib;

  # A path, not "${../.}/module.nix": that would copy the whole checkout (with target/) to the
  # store on every evaluation.
  module =
    if variant == "previous" then
      "${
        builtins.fetchGit {
          url = repo;
          rev = previousRev;
        }
      }/module.nix"
    else
      ../module.nix;
  # Every option off but the variant's, also those a --flake's host enables
  variantModule =
    { options, ... }:
    {
      imports = [ module ];
      nixosBuildHelpers = lib.mkOverride 10 (
        lib.mapAttrs (_: _: false) (removeAttrs options.nixosBuildHelpers [ "allowUpstreamChanges" ])
        # Don't measure nixpkgs instead of an option that falls back to it
        // lib.optionalAttrs (variant == "current") { failOnUpstreamChanges = true; }
        // lib.optionalAttrs (variant != "upstream") variantOptions
      );
    };

  scenarios = {
    # Edit a file in /etc
    etc.environment.etc."nbh-bench".text = salt;
    # Add a package
    package =
      { pkgs, ... }:
      {
        environment.systemPackages = [ (pkgs.writeTextDir "share/nbh-bench/salt-${salt}" salt) ];
      };
    # Edit a service
    unit.systemd.services.nbh-bench = {
      script = "echo ${salt}";
      wantedBy = [ "multi-user.target" ];
    };
    # Change a kernel parameter: neither /etc nor system.path, only the toplevel
    kernel.boot.kernelParams = [ "nbh-bench=${salt}" ];
  };
  extra = [ variantModule ] ++ lib.optional (scenario != null) scenarios.${scenario};

  fixtures =
    self.inputs.nixpkgs.legacyPackages.${builtins.currentSystem}.callPackage ../tests/fixtures.nix
      { };
  local = import ../tests/configs.nix { inherit fixtures; } // {
    desktop = ./configs/desktop.nix;
  };
in
if flake != null then
  let
    f = getFlake flake;
    own = f.inputs.nixos-build-helpers or null;
  in
  f.nixosConfigurations.${name}.extendModules {
    modules = extra ++ lib.optional (own != null) { disabledModules = [ "${own}/module.nix" ]; };
  }
else
  self.inputs.nixpkgs.lib.nixosSystem {
    system = builtins.currentSystem;
    specialArgs = { inherit overlay; };
    modules = [ local.${config} ] ++ extra;
  }
