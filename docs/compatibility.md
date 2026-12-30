# Compatibility guarantee

For any nixpkgs, and a configuration `C` that it builds:

1. **Same outputs.** Each output an option replaces is the one nixpkgs builds for `C`: the same
   paths, file types, permissions, contents and symlink targets. Options that are off change
   nothing.
2. **Same failures.** Input that nixpkgs' builder rejects is rejected, never built into something.
   (Messages may differ.) Nor does an option reject what nixpkgs accepts.
3. **Any combination.** 1 and 2 hold for every combination of options, with and without
   `system.etc.overlay`.
4. **Fallback instead of guessing.** Where a port of a tool (`install-info`,
   `update-mime-database`) meets input it doesn't reproduce, it runs the tool itself.
5. **Off instead of wrong.** When nixpkgs has a version of code that an option reimplements or
   relies on which we haven't reviewed, that option is off, with a warning, and nixpkgs builds
   that part. The other options stay on. If none can be used, the system is exactly nixpkgs'.
   (`failOnUpstreamChanges` makes it an error, `allowUpstreamChanges` uses the option anyway,
   without any guarantee.)

"Same" is up to:

- **Store hashes**, when an output refers to another output that one of our builders built. Names
  still have to match.
- **`fixDependencies`**: `/run/current-system/sw` instead of the path of `system.path`, wherever
  a module refers to it. The activation script and a service reload dbus, polkit and accounts-daemon
  when their files in it change.
- **`fewerDerivations`**: units link to files in one output instead of one per unit, with the same
  contents. The toplevel has the additional links `etc-metadata-image` and `etc-basedir`, through
  which its activation script finds /etc.
- **The toplevel's `extra-dependencies`**, which contains nixos-build-helpers.
- **The `dir` file of Info pages and the MIME database** (`buildEnv`), when nixpkgs has a newer
  texinfo, shared-mime-info, glib or libxml2 than those we ported, and its output differs. Until the
  port is updated, they are what the older version writes, e.g. with some entries in another order.
  This turns nothing off. The `install-info` and `update-mime-database` checks, which CI runs every
  day with the newest nixpkgs, find it.
- **Messages** in build logs.

`switchToConfiguration`, `systemdBoot` and `wrappers` change behaviour on purpose, so 1 doesn't
cover them. Their guarantee is that the system ends up in the same state, except for what
[design.md](design.md#faster-switches) lists as not covered.

## What tests it

| | on chosen cases | on random cases |
|---|---|---|
| 1, `buildEnv` | `build-env`, `featureful-*` | `build-env-fuzz`: package trees, against `builder.pl` |
| 1, units | `units`: a made-up systemd package, `featureful-*` | `generated-*` |
| 1, `install-info`, `update-mime-database` | `install-info`, `update-mime-database`: the files of a system | the same checks: generated files |
| 1, /etc, its image, toplevel | `featureful-*`, `minimal-*`, `fix-dependencies` | `generated-*`, `nix run .#generated`: configurations |
| 2 | `build-env`, `units` | `build-env-fuzz`; the others only for input nixpkgs accepts |
| 3 | `tests.matrix`: every combination on one configuration | `nix run .#generated`: any 96 seeds in a row have every combination, each on another configuration |
| 4 | `install-info`, `update-mime-database`: must not fall back on real files | the same: must fall back rather than differ |
| 5 | `fallback`; `upstream` finds unknown code in this flake's nixpkgs | |
| Switching | `vm`, `vm-overlay`, `vm-packages-*`, `systemd-boot` | |

`nix flake check` runs all but `tests.matrix` and most of the random configurations. Random cases
are chosen by a seed (`TEST_SEED`, `--from`), so a failure can be reproduced, and new seeds test
something new. `tests/compare-trees.py` defines "same"; every exception above is one of its
flags in `tests/default.nix`.

All of them set `failOnUpstreamChanges`: with an option that's off, they would compare nixpkgs with
itself.

## Supported nixpkgs

Support is per version of the code an option replaces, not per nixpkgs revision: `upstream-code.nix`
lists the versions we know. Many revisions share them. `nix run .#channel-versions` checks that it
has those of every release of the first two rows. CI runs it every day.

| nixpkgs | |
|---|---|
| current stable release | every option |
| `nixos-unstable` since that release branched off | every option, as soon as a change is reviewed |
| previous stable release | what we already support, until its end of life |
| any other | works, with the options off whose code we don't know |

When a new stable release branches off, versions that only older revisions have are removed, and the
commit before that is tagged, to pin.

Two versions that build the same are two entries in a list. If they build something different, the
version also has to select what we do. So far, only `switchToConfiguration` needs that: one hunk of
its patch has a file per version.

## Limits

- This is tested, not proven. The random configurations combine the modules and entries in
  `tests/generated.nix`; a module that isn't in there is covered by 1 only as far as it uses the same
  builders.
- The hashes in `upstream-code.nix` cover the code we reimplement, not everything it
  calls. What `switchToConfiguration`, `systemdBoot` and `fixDependencies` check while building (e.g.
  how switch-to-configuration is wrapped) fails the build instead of turning the option off.
- Only this repository's `upstream` check notices, not the module in a system with another nixpkgs:
  a use of `system.path` in a NixOS module that has none so far (`fixDependencies`).
- `fixDependencies` gives every module `/run/current-system/sw` as `config.system.path`, also modules
  from elsewhere. One that reads it while building fails, or finds nothing, and has to use
  `config.system.build.systemPath`. A service that sees only the store paths its unit refers to
  (`confinement`, `RootDirectory`) doesn't see it. If neither can be changed, turn the option off.
- If nixpkgs or another module gives `system.path` an `apply` of its own, evaluation fails ("already
  declared"), instead of the option being off.
- aarch64-linux evaluates the same code, but isn't tested.
