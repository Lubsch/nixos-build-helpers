{
  outputs =
    { self, nixpkgs }:
    let
      forAllSystems =
        f: nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (s: f nixpkgs.legacyPackages.${s});
      tests = pkgs: import ./tests { inherit pkgs nixpkgs; };
    in
    {
      nixosModules.default = ./module.nix;

      packages = forAllSystems (pkgs: {
        default = pkgs.callPackage ./package.nix { };
      });

      checks = forAllSystems (
        pkgs: (tests pkgs).checks // { package = self.packages.${pkgs.stdenv.hostPlatform.system}.default; }
      );

      # nix build .#tests.matrix
      legacyPackages = forAllSystems (pkgs: {
        tests = tests pkgs;
      });

      apps = forAllSystems (pkgs: {
        # nix run .#bench -- --help
        bench = {
          type = "app";
          meta.description = "Benchmark nixos-build-helpers against nixpkgs";
          program = toString (
            pkgs.writeShellScript "bench" ''
              # A pinned nix client, so that timings don't depend on what's installed
              export PATH=${
                pkgs.lib.makeBinPath [
                  pkgs.nix
                  pkgs.git
                  pkgs.hyperfine
                ]
              }:$PATH
              # Run from the checkout: it needs git history (--previous-rev) and writes results
              exec ${pkgs.python3}/bin/python3 "$(git rev-parse --show-toplevel)/bench/bench.py" "$@"
            ''
          );
        };
        # nix run .#profile -- --help
        profile = {
          type = "app";
          meta.description = "Profile nixos-build-helpers' builders, a rebuild and its evaluation";
          program = toString (
            pkgs.writeShellScript "profile" ''
              # Pinned, like the benchmark's
              export PATH=${
                pkgs.lib.makeBinPath [
                  pkgs.nix
                  pkgs.git
                  pkgs.valgrind
                  pkgs.util-linux
                  pkgs.strace
                  pkgs.inferno
                ]
              }:$PATH
              exec ${pkgs.python3}/bin/python3 "$(git rev-parse --show-toplevel)/bench/profile.py" "$@"
            ''
          );
        };
        # nix run .#generated -- --help
        generated = {
          type = "app";
          meta.description = "Compare random NixOS configurations with nixpkgs";
          program = toString (
            pkgs.writeShellScript "generated" ''
              cd "$(${pkgs.git}/bin/git rev-parse --show-toplevel)"
              exec ${pkgs.python3}/bin/python3 tests/generated.py "$@"
            ''
          );
        };
        # nix run .#channel-versions
        channel-versions = {
          type = "app";
          meta.description = "Find versions of nixpkgs' code in the supported channels that upstream-code.nix doesn't list";
          program = toString (
            pkgs.writeShellScript "channel-versions" ''
              cd "$(${pkgs.git}/bin/git rev-parse --show-toplevel)"
              exec ${pkgs.python3}/bin/python3 tests/channel-versions.py "$@"
            ''
          );
        };
        # nix run .#check-deps -- <flake>#nixosConfigurations.<name>
        check-deps = {
          type = "app";
          meta.description = "Check that /etc of a NixOS system doesn't depend on system.path";
          program = toString (
            pkgs.writeShellScript "check-deps" ''
              exec ${pkgs.python3}/bin/python3 ${./bench/check_deps.py} "$@"
            ''
          );
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            cargo
            rustc
            rustfmt
            clippy
            python3
          ];
        };
      });
    };
}
