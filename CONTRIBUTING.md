# Working on nixos-build-helpers

- [docs/compatibility.md](docs/compatibility.md): what the options guarantee, and which check
  tests it. A change that needs a new exception belongs there first.
- [docs/design.md](docs/design.md): how each option works.

## Development

```sh
nix develop
cargo test
nix flake check -L                                       # all checks, including VM tests (~3 min)
nix build -L .#checks.x86_64-linux.build-env-fuzz        # one of them
.github/run-checks.sh [--nixpkgs <flake>] <check>...     # some, evaluated one after the other, as in CI
.github/failures.sh [<run id>]                           # what failed in CI, and how to build it (no login)
nix run .#generated -- --from 1000 --count 96            # random configurations, new seeds
nix build -L .#tests.generated.seed-1010                 # one of them, with its log
```

Evaluating a test system takes up to 1.5 GiB, which nix keeps until it's done building. So build
many of them (`tests.matrix`, several checks at once) with several nix processes, as
`nix run .#generated` does.

A bug in a builder gets a case in `tests/configs.nix` or `tests/fixtures.nix`, besides its fix. To
see whether a test notices something, break the builder on purpose.

## How the tests work

- **Differential tests** (`nix flake check`): every output is built by nixpkgs and by us and
  compared file by file, without following symlinks (`tests/compare-trees.py`), on a minimal
  configuration and one exercising the edge cases of every builder (`tests/configs.nix`,
  `tests/fixtures.nix`: collisions and priorities in `buildEnv`, symlinked directories, globs,
  dotfiles, file modes and owners, content needing escapes in the composefs dump, units
  overriding upstream or package units, masked units, drop-ins, …), for every option alone and
  all combined. This includes the whole toplevel (activation script, `$out/etc`, which
  `switch-to-configuration` reads, …), so a replaced output that's wired up differently is
  caught too. `buildEnv` is additionally compared on synthetic environments, including inputs
  both must reject. Outputs whose inputs come from another of our builders (e.g. units referring
  to `system.path`) are compared with store hashes normalized; everything else is byte-exact.
  `nix build .#tests.matrix` runs all 96 combinations of options.
- **Drift detection** (`upstream-code.nix`): hashes of the code in nixpkgs we reimplement or rely
  on (`builder.pl`, `build-composefs-dump.py`, `generateUnits`, the etc builder, the
  `install-info` loop of `documentation.nix`, `xdg/mime.nix`'s update-mime-database, the lines using
  `system.path` for `fixDependencies`). Not the versions of texinfo, shared-mime-info, glib and libxml2: a port that's
  behind them still writes a valid file ([compatibility.md](docs/compatibility.md)), and the
  differential tests notice. The module checks those of the enabled options at evaluation time against
  the nixpkgs the system is built with (`lib/upstream-check.nix`, a few ms), and turns
  an option off whose code it doesn't know (`tests/fallback.nix`). All other tests set
  `failOnUpstreamChanges`, so that they never compare nixpkgs with itself.
  `tests/upstream.nix` checks the same with sed and grep (which also tests the module's
  implementation) and searches all of `nixos/modules` for new uses of `system.path`. Review the
  upstream change, port it with a test, add the hash.
- **VM tests** boot a system with all options, with and without the overlay, and switch to a
  changed configuration (units must be restarted, /etc updated).
  With `switchToConfiguration`, a user manager (a lingering user) must neither be reexecuted nor
  reloaded by a switch that changes only system units, and reloaded by one changing a user unit
  or only adding a package with a user unit (which it must know afterwards).
  `tests/vm-reload.nix` checks when a switch reloads systemd, and that a reload after it changes
  nothing.
  `tests/systemd-boot.nix` installs systemd-boot to an extra disk with upstream's installer and
  ours and compares the ESPs, checks that bootctl is skipped only with the marker, and that an
  unmounted ESP still fails. Then it runs `tests/systemd-boot-fuzz.py`, which also runs without a VM
  (`unshare -Urm`, see its docstring), e.g. with another version of upstream's builder.

## Updating nixpkgs

nixos-build-helpers is tested against the nixpkgs in `flake.lock`. To update it:

```sh
nix flake update nixpkgs
nix flake check -L                  # differential tests, drift detection, VM tests
nix run .#generated                 # random configurations, every combination of options
nix run .#bench -- rebuild          # nothing got slower
```

[`update.yml`](.github/workflows/update.yml) does this every day in CI, for the newest nixpkgs of the
locked release and for `nixos-unstable`. If everything passes, it opens a pull request with the new
`flake.lock`, otherwise an issue with each failed check, the command
that builds it with the same nixpkgs, and the end of its log. (In a checkout, build `.#checks.…`
instead of `github:…#checks.…`, to test a fix.) It never adds hashes. (`nix flake update` takes nixpkgs from your
flake registry, CI from the channel of the release that's locked.)

Users may be on any release of a supported channel, not only the newest:

```sh
nix run .#channel-versions          # which versions the channels had that upstream-code.nix doesn't list
```

It prints the first release with each, to test as below before adding the hash.

To test against another nixpkgs without updating the lock, e.g. the one a system follows:
`nix flake check -L --override-input nixpkgs github:NixOS/nixpkgs/<rev>`. The comparisons with
nixpkgs' tools (install-info, update-mime-database, stdenv's setup) then use that nixpkgs' tools.

What can fail, and what to do:

- **A hash in `upstream-code.nix`** (`checks.upstream` prints `CHANGED: <file> (<range>):
  <hash>`, the module warns and turns the option off): review the change, e.g.
  `git diff <old-rev> <new-rev> -- <file>` in nixpkgs. Port what changed to the builder that
  reimplements it (and add a case to `tests/configs.nix` or `tests/fixtures.nix` that exercises it),
  then add the printed hash to `known`, with a note on what
  changed. For a change that doesn't matter (a comment, formatting), only the hash. Older versions stay listed as long as
  [a supported nixpkgs](docs/compatibility.md#supported-nixpkgs) has them, if the output is the same.
- **The uses of `system.path`**: look at what's new or changed in the printed lines. A line without ` = ` is printed after the
  setting it is in: a move to another setting matters too. A use at run
  time (a path in a unit, a file in /etc, a restart trigger) works with `fixDependencies`; a use at
  build time (a derivation reading `system.path`'s contents) doesn't and needs an exception. Also
  add a new file to `systemPathUses.files`.
- **`checks.stdenv-state`**: a buildCommand no longer sees the same with stdenv's state as saved by
  `lib/stdenv-state.nix` as after stdenv's setup. The diff shows what's missing.
- **`checks.install-info`**: a new texinfo writes a different `dir` file. Diff
  `install-info/install-info.c` between the two releases and port what changed to
  `src/install_info.rs`. For a longer run than the check's:
  `TEST_SEED=1 python3 tests/install-info.py <texinfo>/bin/install-info <nixos-build-helpers> <system.path>/share/info 5000`.
- **`checks.update-mime-database`**: a new shared-mime-info, glib or libxml2 writes a different
  database. Diff what the port reimplements:
  `src/update-mime-database.cpp` of shared-mime-info (its version also ends up in the `version`
  file, from the package's version), `glib/ghash.c` (`g_str_hash`, lookup, insertion,
  `g_hash_table_maybe_resize`, `g_hash_table_resize`, `g_hash_table_foreach`), libxml2's parser
  where it builds trees (namespaces, attribute defaults and normalization), `xmlStaticCopyNode`,
  `xmlCopyProp`, `xmlsave.c` and the escape tables (`codegen/escape.inc`). Port what changed.
  For a longer run than the check's:
  `TEST_SEED=1 python3 tests/update-mime-database.py <shared-mime-info>/bin/update-mime-database <version> <nixos-build-helpers> <system.path>/share/mime/packages 5000`
  (the port must not run update-mime-database for real package files: it fails then).
- **A check of the shape of nixpkgs' code** (`upstreamChecks` in `modules/common.nix`: buildEnv's
  build command, the etc activation commands, the wrappers script) or **a patch that doesn't
  apply** (`patches/switch-to-configuration.patch`): adapt
  the module, or rebase the patch onto the new file. A hunk that can't apply to every supported
  version goes into a file per version (`patches/switch-to-configuration-fragment-paths-*.patch`,
  selected in `modules/switch-to-configuration.nix`). The VM tests and `tests/systemd-boot.nix`
  check the behaviour.
- **A differential test** (`compare-trees.py` lists the differing entries): nixpkgs' output
  changed in a way the hashes don't cover, e.g. through a dependency of a builder. Port it.

Until then, users get nixpkgs' own builder for the option concerned (`modules/common.nix`,
`enabled`). A new check of what nixpkgs looks like goes into `upstreamChecks` there, not into an
assertion.

To compare random configurations on another nixpkgs:
`nix run .#generated -- --nixpkgs github:NixOS/nixpkgs/nixos-unstable --count 12`.

## Benchmarks

```sh
nix run .#bench -- builders [--config desktop] [--overlay] [--runs 12]
nix run .#bench -- buildenv [--config desktop] [--runs 50]
nix run .#bench -- rebuild  [--config desktop] [--overlay] [--runs 5] [--scenario etc package unit]
nix run .#bench -- rebuild --flake /path/to/flake --name host   # any nixosConfigurations.<name>
nix run .#bench -- rebuild --nix iets                           # time eval and build with another client
```

Three variants are compared: `upstream` (nixpkgs), `previous` (this repository at
`--previous-rev`, by default the last version before the differential tests) and `current`.

- `builders` times each replaced build command *inside* the build sandbox, 12 times in a row,
  dropping 2 warmup runs. That's the cost of the builder itself, without sandbox setup and
  scheduling. Composite steps upstream runs in separate derivations (the composefs dump) are
  summed; steps all variants share (mkcomposefs, fsck.erofs) are included; `system.path`'s
  `postBuild` (glib-compile-schemas, `extraSetup`) is excluded.
- `rebuild` times what you wait for after a small change to an already built system:
  evaluating the system, then `nix build` of the toplevel. Every run makes a unique change, so
  everything depending on it is really rebuilt:
  `etc` edits a file in /etc, `package` adds a package, `unit` edits a service, `kernel` changes a kernel parameter (only the toplevel).
  Runs of all variants are interleaved in shuffled order, to spread machine drift over them.
  The number of derivations a change rebuilds is counted once per combination (it's
  deterministic). Measured are upstream, every option of the current version alone, and all
  options of the current and the previous version.

Tables show the median and the interquartile range. Results are also appended to
`bench/results.jsonl`. The `desktop` configuration (`bench/configs/desktop.nix`) is a small
desktop from public packages; `featureful` and `minimal` are the test configurations.

## Profiling

Where the time goes, to find what to optimize next:

```sh
nix run .#profile -- builders [--config desktop] [--overlay] [--only build-env]
nix run .#profile -- rebuild  [--config desktop] [--overlay] [--scenario etc package unit] [--variant upstream]
nix run .#profile -- eval     [--config desktop] [--overlay] [--scenario etc] [--nix iets]
```

The tools are pinned and need no privileges (perf needs a lower `perf_event_paranoid`). Tables are
printed, details are in `profiles/<kind>/`:

- `builders` runs each command on the inputs it has in the system, under callgrind (instructions
  per function, `callgrind.out` for kcachegrind) and strace (`strace.txt`). Compare instruction
  counts between commits: unlike wall time, they hardly depend on the machine's load. They leave out
  the kernel, where `build-env` spends most of its time: look at its system calls. strace slows
  each call down, so its times only compare calls with each other.
- `rebuild` records when nix starts and finishes each derivation after a small change: the chain
  the build waited for, and the time in which nothing was being built (`trace.json` for
  ui.perfetto.dev).
- `eval` samples the evaluation (`eval.svg`, a flame graph).

Times depend on the clock and on other programs, by up to 3× on a laptop. Both tools time a fixed loop
around their runs (`bench/steady.py`); the profiler repeats disturbed runs, and both print the
machine's state and a warning if the times aren't comparable. Then close what's busy, plug in, and run
it again.
