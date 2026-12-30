# Compatibility guarantee

For a nixpkgs that passes the [drift checks](../CONTRIBUTING.md#how-the-tests-work), and a configuration `C` that nixpkgs builds:

1. **Same outputs.** Each output an option replaces is the one nixpkgs builds for `C`: the same
   paths, file types, permissions, contents and symlink targets. Options that are off change
   nothing.
2. **Same failures.** Input that nixpkgs' builder rejects is rejected, never built into something.
   (Messages may differ.) Nor does an option reject what nixpkgs accepts.
3. **Any combination.** 1 and 2 hold for every combination of options, with and without
   `system.etc.overlay`.
4. **Fallback instead of guessing.** Where a port of a tool (`install-info`,
   `update-mime-database`) meets input it doesn't reproduce, it runs the tool itself.
5. **Loud drift.** When nixpkgs changes code that an enabled option reimplements or relies on,
   evaluation fails, unless `allowUpstreamChanges` is set.

"Same" is up to:

- **Store hashes**, when an output refers to another output that one of our builders built. Names
  still have to match.
- **`fixDependencies`**: `/run/current-system/sw` instead of the path of `system.path`, wherever
  a module refers to it.
- **`fewerDerivations`**: units link to files in one output instead of one per unit, with the same
  contents. The toplevel has the additional links `etc-metadata-image` and `etc-basedir`, through
  which its activation script finds /etc.
- **The toplevel's `extra-dependencies`**, which contains nixos-build-helpers.
- **Messages** in build logs.

`switchToConfiguration`, `systemdBoot` and `wrappers` change behaviour on purpose, so 1 doesn't
cover them. Their guarantee is that the system ends up in the same state, except for what
[design.md](design.md#faster-switches) lists as not covered.

## What tests it

| | on chosen cases | on random cases |
|---|---|---|
| 1, `buildEnv` | `build-env`, `featureful-*` | `build-env-fuzz`: package trees, against `builder.pl` |
| 1, `install-info`, `update-mime-database` | `install-info`, `update-mime-database`: the files of a system | the same checks: generated files |
| 1, /etc, its image, units, toplevel | `featureful-*`, `minimal-*`, `fix-dependencies` | `generated-*`, `nix run .#generated`: configurations |
| 2 | `build-env` | `build-env-fuzz`; the others only for input nixpkgs accepts |
| 3 | `tests.matrix`: every combination on one configuration | `nix run .#generated`: any 48 seeds in a row have every combination, each on another configuration |
| 4 | `install-info`, `update-mime-database`: must not fall back on real files | the same: must fall back rather than differ |
| 5 | `upstream`, and evaluating every test system | |
| Switching | `vm`, `vm-overlay`, `systemd-boot` | |

`nix flake check` runs all but `tests.matrix` and most of the random configurations. Random cases
are chosen by a seed (`TEST_SEED`, `--from`), so a failure can be reproduced, and new seeds test
something new. `tests/compare-trees.py` defines "same"; every exception above is one of its
flags in `tests/default.nix`.

## Limits

- This is tested, not proven. The random configurations combine the modules and entries in
  `tests/generated.nix`; a module that isn't in there is covered by 1 only as far as it uses the same
  builders.
- The hashes and versions in `upstream-code.nix` cover the code we reimplement, not everything it
  calls. Not hashed: the sources that `patches/` apply to (a patch that no longer applies fails the
  build).
- aarch64-linux evaluates the same code, but isn't tested.
