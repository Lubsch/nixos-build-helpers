# How each option works

What the options change and why, in detail. The guarantee they're held to is in
[compatibility.md](compatibility.md), short numbers are in the [README](../README.md).

## What the builders replace

| option | replaces | upstream builder |
|---|---|---|
| `etc` | `system.build.etc` | bash, one `makeEtcEntry` call per file |
| `etcOverlay` | `system.build.etcMetadataImage` (with `system.etc.overlay`), implies `etc` | python (`build-composefs-dump.py`) in its own derivation. We build /etc and its image in one derivation |
| `systemdUnits` | `system-units`, `user-units`, `initrd-units`, `nspawn-units` (`generateUnits`) | bash, several commands per unit |
| `buildEnv` | `system.path` (`/run/current-system/sw`), its `install-info` loop and `update-mime-database` | perl (`buildenv/builder.pl`), one `install-info` per Info file, C++ |

## `fixDependencies` and `fewerDerivations`

`fixDependencies` doesn't replace a builder but cuts the dependencies on `system.path`:
upstream, /etc links the dbus configuration and `/etc/terminfo` (and through dbus, the units)
to `system.path`, so /etc is rebuilt whenever a package is added or removed, and can't be built
before `system.path` is. Other modules do the same: polkit's `restartTriggers`, the environment
of accounts-daemon and paretosecurity, the crontabs of cron and fcron, GNOME's and LXQt's session
variables. With `fixDependencies`, the settings that make /etc or the units of most systems depend
on it get `/run/current-system/sw` instead, the same `system.path` at run time: dbus' packages,
`/etc/terminfo`, polkit's `restartTriggers`, accounts-daemon's `XDG_DATA_DIRS` and GNOME's directory of
Nautilus extensions. `config.system.path` itself stays the real one. So any other module works as with
nixpkgs, also one that reads `system.path` while building, and only makes /etc or its unit depend on
it, as there (cron with `systemCronJobs`, fcron, paretosecurity, LXQt). Use
`nix run .#check-deps -- <installable>` to check that /etc of a system doesn't depend on
`system.path` (it walks the derivation graph and prints the chain if it does).

What changes at run time: these settings lead to the new packages right after the switch,
through `/run/current-system/sw`, also processes that were already running. But services that read
its files only when they start aren't restarted by a changed unit anymore: dbus (system and session
buses), polkit and accounts-daemon. So the activation script compares the files they read in the
old and the new `system.path`, and asks switch-to-configuration to reload or restart those that
run, if they differ. (nixpkgs does it on every package change.) A service of its own,
`nixos-build-helpers-reload-user-dbus`, reloads the session buses. `tests/vm-packages.nix` compares
what they find after a switch with nixpkgs.

`fewerDerivations` removes derivations from the way between a change and the toplevel. Each
level costs ~0.1 s, mostly nix's scheduling, even when the build itself takes milliseconds:
- `environment.etc.<name>.text` that refers to no store paths is written at evaluation time
  (`builtins.toFile`) instead of by a `writeText` derivation.
- The activation script finds /etc (with the overlay: the metadata image and basedir) through
  `$systemConfig` at run time, instead of having their store paths built in. The overlay
  snippet is still upstream's, with only those paths replaced.
- `boot.json`'s input is part of the toplevel's commands, instead of a derivation that every new
  kernel, initrd or kernel parameter rebuilds. The commands are still upstream's: we load its
  `bootspec.nix` with a `writeText` that puts the text there.
- With `systemdUnits`, the units' derivation writes the unit files itself, into a second output
  (`system-units-files`), instead of one derivation per unit. The units still link there, i.e.
  outside of systemd's search path, so systemd sees them as before (e.g. as "linked"; the VM
  test compares `systemctl list-unit-files` with a system without nixos-build-helpers). Units
  whose `unit` was set to something else than upstream's derivation of their `text` are linked
  as before. This costs ~100 KiB per generation instead of sharing unchanged units.

So `activate` no longer depends on /etc, and `boot.json` has no derivation: after editing a plain /etc file, only
/etc and the toplevel are built, and after editing a service, its script, the units, /etc and
the toplevel.

## Faster switches

Three more options make `switch-to-configuration` (what a switch waits for after the build)
faster. Unlike the options above, they change behaviour, so they're tested by checking
behaviour, not output:

| option | replaces | saves per switch |
|---|---|---|
| `switchToConfiguration` | `switch-to-configuration` (patched, `patches/switch-to-configuration.patch`) | ~240 ms, ~140 ms more when systemd didn't change, ~70 ms more when nothing the user manager loads did, ~200 ms more when nothing the system manager loads did |
| `systemdBoot` | systemd-boot's installer (patched builder, `patches/systemd-boot-builder.patch`) | ~30 ms (one third of the installer), more on a real ESP |
| `wrappers` | the script of `suid-sgid-wrappers.service` (upstream's, behind a check) | ~65-110 ms when the wrappers didn't change |

`switchToConfiguration`:
- Upstream waits for systemd's events to settle by polling D-Bus every 250 ms, until an interval
  without messages: every switch waits that interval at least once. The patch polls every 10 ms.
  A unit failing within 10 ms after its start job finished is still reported; one failing
  between 10 and 250 ms later isn't anymore (it shows up in `systemctl --failed`, of course).
- Upstream reexecutes every user manager on every switch (~140 ms). The patch reexecutes it only
  when it would run another binary or `etc/systemd/user.conf` changed, like upstream does for
  PID 1. The binary it runs is the one of the process in `user@<uid>.service`'s init.scope (cgroup
  v2), looked up by the root parent: the user may not read `/proc/<pid>/exe` of its own manager
  (the kernel's ptrace check also compares capabilities). If it can't be found, it reexecutes as
  before.
- Upstream reloads every user manager (~70 ms). The patch reloads only after a reexecution, or
  when something a reload reads changed with the toplevel: every directory of the manager's unit
  search path (`UnitPath`, as the manager reports it) below `/run/current-system` or `/etc`, i.e.
  `/etc/systemd/user` but also units of packages in `/run/current-system/sw/{share,etc/xdg}/systemd/user`
  and `/etc/profiles/per-user/<user>`, plus the generators (`/etc/systemd/user-generators`,
  `user-environment-generators`), presets, and what systemd's own generators read
  (`/etc/environment.d`, the xdg autostart directories of the manager's `XDG_CONFIG_DIRS`). They're
  compared between the old and the new toplevel by content, not by path: with the /etc overlay,
  some are directories of each generation's /etc. If the manager's search path can't be read, it
  reloads. Not covered, since no switch changes them: units edited in `~/.config/systemd/user`
  (or other profiles) without `systemctl --user daemon-reload`, which a switch used to pick up.
  Generators added through NixOS that read other files would need to be listed here.
- Upstream reloads the system manager on every switch (~150 ms, and ~50 ms in which it applies all
  units' cgroup settings again, before it answers). The patch does it only when it was reexecuted
  or something a reload reads changed:
  - `/etc/systemd/system` or systemd's own directory is another store path. The same contents aren't
    enough: systemd remembers the paths of drop-ins in the store, where the old ones may be
    garbage collected.
  - The rest of `/etc/systemd` (`system.conf`, generators, presets) or a file systemd's generators
    read (`fstab`, `crypttab`, `locale.conf`, …) has other contents. A generator that isn't in
    `KNOWN_GENERATORS` may read anything, so then all of `/etc` is compared.
  - In a directory of the search path outside of the toplevel (`/run/systemd/system`,
    `/etc/systemd/system.control`, …), something was changed (ctime) since systemd last loaded its
    units.
  - The last switch didn't get to its reload: `/run/nixos/daemon-reload-pending` exists from before
    the activation until systemd knows the new units.

  If any of it can't be read, it reloads. Not covered: a search path directory outside of the
  toplevel that was deleted as a whole, by hand and without `systemctl daemon-reload`.
  `tests/vm-reload.nix` runs a `daemon-reload` after each of its switches and checks that it
  changes nothing systemd knows of its units.
- The activation script remounts the special file systems (`/dev`, `/proc`, `/run`, …) on every
  switch, with two processes each (~15 ms). The option's snippet records what the kernel reports
  for them afterwards (`/proc/self/mountinfo`: ids and options) in `/run/nixos/special-mounts`, and
  remounts all of them unless that and the script with the configured options are still the same.
  Not covered: sizes in percent after the machine's memory changed.
- What a switch does to bring units to the configured state doesn't depend on either: it's planned
  from the active units and the old and new unit files before the reexecution and reload
  (restarting changed units, starting active targets again, which starts what they want that was
  stopped by hand or failed, after `reset-failed`), and that's unchanged.
- Upstream asks systemd for the `FragmentPath` of every active unit, one D-Bus call after the
  other, to skip units not loaded from the NixOS unit directory: ~30 ms for ~200 active units, the
  longest part of planning a switch (measured as the gap between the boot loader and the
  activation script). The patch sends all the calls at once and collects the replies with local
  filters on the connection while `process` dispatches systemd's signals as usual (~10 ms
  measured in Python, less in Rust). A unit without an answer (an error, a 5 s timeout) is asked
  for alone, as upstream does, so the result is the same. In both scopes (system and user).
- The wrapper (`bin/switch-to-configuration`, which sets the environment) stays upstream's; the
  program it runs is swapped in the toplevel's builder. The build fails if the wrapper isn't
  made as before, and if the patch doesn't apply to a new nixpkgs.

`systemdBoot` (only with `boot.loader.systemd-boot.enable`): upstream's builder is patched where
upstream's installer names it, at build time (it's the template with the system's values filled
in, which the patch's context doesn't contain), and run byte-compiled without `site` (stdlib only):
- `nix-env --list-generations` (~20 ms, and the profile's lock) is replaced by listing the
  profile's `<profile>-<n>-link`s.
- `check-mountpoints` (bash and `findmnt`) is replaced by the same check against
  `/proc/self/mountinfo`.
- `copy-extra-files` isn't started when it's only its interpreter line (no `extraFiles`).
- `bootctl update` (over Varlink) only runs when the systemd package changed since it last ran.
  That's recorded on the ESP (`loader/.nixos-bootctl-update`), so a new or restored ESP is
  updated. It's what bootctl would find anyway: its own boot loader, same version. Not covered:
  someone replacing the boot loader on the ESP by hand, which `bootctl update` would have undone
  only if it was older.
- Not patched: the entries, kernels and initrds it writes, the garbage collection, `syncfs`.

Measured in an unprivileged user and mount namespace, with a tmpfs as the ESP and this machine's 10
generations, after a first install (hyperfine, 30 runs):

| installer | wall time |
|---|---|
| upstream | 93.7 ms ± 4.1 |
| patched, run as source | 67.7 ms ± 5.7 |
| patched, byte-compiled, `-S` | 61.9 ms ± 5.0 |

On a real ESP (vfat, fsync) and with a real `bootctl`, upstream's installer took ~185 ms in
switches; the patched one saves the starts of bootctl, nix-env, bash and findmnt there too.
`tests/systemd-boot.nix` checks that both write the same ESP, byte for byte.

`wrappers` (only when nixpkgs defines `suid-sgid-wrappers.service`): `sysinit-reactivation.target`
restarts the unit on every switch, and its script makes every wrapper again in a new directory,
starting ~5 processes per wrapper (cp, chmod, chown, chmod; setcap): ~65-110 ms for 11 wrappers.
The script rarely changes (it was the same in 24 generations in a row here). The option runs
upstream's script unchanged, behind a check that skips it, with bash builtins only (no process):
- After a run, a stamp (`/run/wrappers/.nixos-build-helpers-stamp`) records the hash of the script
  and the directory it made. A later run with the same script skips when `/run/wrappers/bin` is
  still that directory (`-ef`) and every wrapper exists in it.
- So it runs again for a changed or new wrapper (another script), after a reboot (`/run` is a
  tmpfs), after a run without the option (a new directory), and when a wrapper was deleted.
- Not covered: a wrapper whose mode, owner, capabilities or contents someone changed by hand,
  which a switch used to undo. Only root can write there.
- The build fails if upstream's script no longer makes its directory with `mktemp` into
  `$wrapperDir`, or doesn't name every wrapper as `"$wrapperDir/<program>"`. The VM test compares
  the wrappers (mode, owner, size, capabilities) with nixpkgs' and checks the skip, a deleted
  wrapper and a changed script.

## Builders: measurements

Measured on the `desktop` configuration (`bench/configs/desktop.nix`, 192 packages,
system.path with ~10k entries) with `system.etc.overlay`, on an Intel i5-1235U, NixOS. See [CONTRIBUTING.md](../CONTRIBUTING.md#benchmarks)
for the methodology and how to reproduce.

**Builders** (median of 10 runs inside the build sandbox, interquartile ranges in
`bench/results.jsonl`):

| output | nixpkgs | nixos-build-helpers | |
|---|---|---|---|
| `system-units` | 1266 ms | 10.2 ms | 124× |
| /etc with the overlay: `etc` and `etcMetadataImage` (incl. mkcomposefs, fsck.erofs) | 734 ms (3 derivations) | 9.1 ms (1 derivation) | 80× |
| `etc` without the overlay | 653 ms | 6.7 ms | 97× |
| `initrd-units` | 416 ms | 5.1 ms | 82× |
| `user-units` | 167 ms | 6.4 ms | 26× |
| `system.path` (without `postBuild`) | 258 ms | 78 ms | 3.3× |

The bash builders spend their time starting a process or more per file (`ln`, `mkdir`, …), the
Rust builders only do the system calls.

**buildEnv** in detail (`nix run .#bench -- buildenv`: the builders run directly on the same
attributes, with hyperfine, median of 50, warm cache):

| builder | wall time | output vs `builder.pl` |
|---|---|---|
| `builder.pl` (nixpkgs) | 206 ms | |
| previous version (`5bf9b24`) | 40.3 ms | 1530 of 9995 entries differ |
| current | 35.6 ms | identical |

Both walk all packages in one pass. The previous version merged two directories whenever both
existed, but `builder.pl` links a directory whole if both packages' paths resolve to the same one
(e.g. icon themes linking `share/icons/Adwaita` from adwaita-icon-theme). That's what the 1530
differences are, and what makes the current version faster: it creates ~1400 fewer entries (894
→ 214 `mkdir`s).

Most of its time goes into the kernel creating links, ~6 µs each. Two threads create them while
another reads the packages and decides, in order, what to link: 112 instead of 145 ms in the
sandbox for a desktop with 20,000 entries (in a build of ~0.8 s, which varies by more). More
threads don't help, because half of the links are in `share/man/man3`, and the kernel locks a
directory for each new entry. Tried without a gain: reading directories in several threads,
`symlinkat` relative to an open directory, and io_uring (works in the sandbox, but the kernel hands
each `symlinkat` to a worker thread, where they wait for the same lock: twice as slow in one directory).

Linking is only part of `system.path`'s build. Of ~630 ms for the `desktop` configuration
(`nix-store --realise`, timestamps inside the builder), ~120 ms pass before the builder starts
(the daemon, the sandbox with ~1800 input paths), 40 ms in stdenv's setup, 76 ms linking, 231 ms
in `postBuild` (`update-mime-database` 162 ms, `install-info` 62 ms) and 160 ms after it
(registering the ~20k entries of the output, deleting the build directory). `buildEnv` also:
- runs the build command without stdenv's setup, like [`toplevel`](#toplevel).
- replaces the loop of `documentation.info` that runs `install-info` once per Info file (37 in
  `desktop`) with `nixos-build-helpers install-info`, a port of texinfo's `install-info.c` that
  does them all in one process and writes the same `dir` file, byte for byte. What it doesn't
  reproduce runs `install-info` itself, on the `dir` file as made so far: compressed or truncated
  Info files, input `install-info` rejects (or overflows its buffer on, which aborts it), an
  existing `dir` file, a locale in the environment, and two entries of one new section whose
  names differ only in case, whose order would be up to glibc's `qsort`. `tests/install-info.py`
  compares the two on the test system's Info files (which must not need `install-info`) and on
  generated ones.

Together ~60 ms per package change (`desktop`: 637 → 576 ms, median of 8): `install-info` takes
~10 ms instead of 62, stdenv's setup ~20 ms instead of 50.

`buildEnv` also replaces `xdg.mime`'s `update-mime-database` (162 ms) with
`nixos-build-helpers update-mime-database`, a port of shared-mime-info's update-mime-database.cpp
(2.4 to 2.5.1) that writes the same MIME database, byte for byte (~45 ms for the ~1050 files of
`freedesktop.org.xml` and three more packages, against ~165 ms):
- update-mime-database writes several files (`subclasses`, `icons`, the order of equal weights
  in `globs`, the string table of `mime.cache` and so every offset in it) in the order of glib's
  hash tables. `src/ghash.rs` is glib's GHashTable (hash, sizes, probing, the in-place resize),
  so it iterates in the same order.
- The per-type XML files are libxml2's: `src/mime_xml.rs` parses what xmlParseFile builds for the
  package files (namespaces, references, the internal DTD subset's default `xmlns`, attribute
  defaults and normalization), what xmlDocCopyNode does to a copied element's namespaces, and
  xmlSaveFormatFileEnc's formatting and escaping. Its quirks are kept, e.g. `mime.cache` gets no
  offsets for its type list (it looks up the lines of `types`, with their newline).
- Anything it doesn't reproduce, it finds before writing anything and runs update-mime-database
  instead: input outside of what it parses (entities, CDATA sections, processing instructions in
  the document, external DTDs, malformed files, which update-mime-database skips with a warning),
  numbers out of range (update-mime-database checks `errno` without resetting it), the glob `*`
  (update-mime-database reads past its end), fsync enabled, a media directory that isn't one.
- Not reproduced: update-mime-database's messages (`postBuild` sends its stdout to /dev/null,
  its stderr goes to the build log).
- Data oriented: the parsed files are flat arrays of nodes, attributes and namespaces with spans
  of the input, the database is arrays linked by indices, the output is one buffer; the buffers
  are allocated up front from counts of the input.
- `tests/update-mime-database.py` compares the two on the test system's package files (which
  must not need update-mime-database) and on generated ones covering what it processes. Locally,
  it was also compared on 4000 generated runs, against 2.4 (glib 2.88.1, libxml2 2.15.3) and
  2.5.1 (glib 2.90.0, libxml2 2.15.4). Other versions aren't rejected, see
  [compatibility.md](compatibility.md).

## Rebuilds

**Rebuilding after a small change**, i.e. what `nixos-rebuild` waits for until activation
(evaluation + build, median of 5):

| change | nixpkgs | all options | derivations built |
|---|---|---|---|
| edit a file in /etc | 2.2 s | 1.6 s | 8 → 2 |
| add a package | 4.8 s | 2.5 s | 17 → 7 |
| edit a service | 3.6 s | 1.8 s | 10 → 4 |

With iets as evaluator (eval ~0.9 s). With nix 2.34, eval takes ~5.5 s instead and dominates the
total.

What the options achieve:
- `systemdUnits`, `etc`, `etcOverlay` take their derivations from ~0.1–1.2 s to milliseconds.
  They are on the critical path of almost every rebuild.
- `fixDependencies` alone doesn't make rebuilds faster: a new package no longer rebuilds /etc
  and the units (17 → 12 derivations), but `system.path` still has to be built before the
  toplevel. Combined with the other options, it takes /etc off the critical path.
- `fewerDerivations` saves ~0.1 s per level it removes (up to 3 for an /etc change). The
  build itself after an /etc edit takes 0.3 s with `nix build`, 0.6 s with `iets build`.
- `buildEnv` saves ~0.2 s per package change.
- Evaluation takes about as long as without the options: all build options add 0.2% function
  calls (`NIX_SHOW_STATS=1`, desktop configuration).
- What remains is mostly nix's overhead per derivation (scheduling, sandbox setup), so having
  fewer derivations is the next lever.

## toplevel

Every change rebuilds the toplevel. Its build command is nixpkgs', run differently
(`system.systemBuilderArgs`):
- stdenv's setup takes about half of the time. `lib/stdenv-state.nix` runs it once, in a derivation
  that only changes with stdenv, and saves what it leaves behind: functions, variables, shell
  options. Loading that takes ~2 ms instead of ~40. With inputs, whose setup hooks could do
  anything, the setup still runs. `tests/stdenv-state.nix` compares what a build command sees.
  `system.path`, the units and /etc (without the overlay, whose /etc needs no stdenv) are built like
  this too: of a desktop's 764 unit files, in 169 instead of 186 ms, and its /etc in 144 instead of 166.
- It starts a process for almost every link. stdenv's bash has `ln`, `mkdir` and `dirname` as
  builtins that can be loaded (`lib/loadable-builtins.sh`), for the calls they do like coreutils.
  That halves the number of processes (38 → 20).

## Wrapping instead of copying

The module wraps upstream's values: `buildEnv` only swaps the build command of upstream's
`system.path`, `fixDependencies` changes only settings that refer to it. Changes in
nixpkgs (another `postBuild` step, another module referring to `system.path`) carry over.

Upstream's value has to come from somewhere once we replace it:
- `system.path` is replaced with the option's `apply`, which gets upstream's value.
- The /etc overlay's activation commands and systemd-boot's installer are read from the option's definitions, leaving out those from our files (`upstreamBuild` in
  `modules/common.nix`).
- `wrappers` reads the script from the definitions of its service.

Evaluating the system once more without our options (`extendModules`, sharing `pkgs`) would be
simpler, but repeats much of the evaluation: 14–24% more function calls.

## Future: a rewrite of the systemd-boot installer

What's left (~60 ms in the namespace) is mostly Python itself: starting it and importing the
modules it needs (argparse, dataclasses, subprocess, …) takes ~50 ms. A rewrite in Rust, as one
more subcommand of `nixos-build-helpers` (so nothing new is built per system), would bring it to
a few milliseconds plus the unavoidable I/O. Notes for it:
- Inputs: the same values upstream's template gets (pass them as arguments or a JSON file at
  build time, like the other builders get `__structuredAttrs`): ESP and XBOOTLDR mount points,
  timeout, editor, console mode, distro name, configuration limit, reboot-for-bitlocker,
  `canTouchEfiVariables`, graceful, boot counting (tries), the extra-files script, systemd's path.
- What it does, in upstream's order (keep it: entries are written after their kernel/initrd, the
  loader.conf after the entries): check the mount points; `bootctl install` (with
  `NIXOS_INSTALL_BOOTLOADER=1`) or `update` over Varlink (ESTALE = current); list generations of
  `system` and every profile in `system-profiles/`, limited to the configuration limit; read each
  `boot.json` (and specialisations); compute the entry files (their names are the SHA-256 of their
  content, with boot counting suffixes `+<tries>[-<done>]` preserved for existing ones); copy
  kernels/initrds/devicetrees that aren't there yet (temp file, fsync, rename); initrd secrets
  (always rebuilt, from the pristine initrd, failure fatal only for the default generation);
  garbage-collect everything else in `EFI/nixos` and `loader/entries/nixos-*.conf`; write
  `loader.conf` (with `preferred` for boot counting); the extra files' bookkeeping in
  `EFI/nixos/.extra-files`; `syncfs` both mounts, also on failure.
- Upstream's builder is mypy-checked and has its own NixOS tests (`nixosTests.systemd-boot`):
  run those against the rewrite, plus `tests/systemd-boot.nix` (same ESP as upstream, byte for
  byte), and add `systemd-boot-builder.py` to `tests/upstream.nix` so that every upstream change
  is reviewed.
- Copying a new initrd (40+ MB on vfat, with fsync) dominates a switch that changes it; that's
  I/O either way.

## Discarded: `system.path` as an image

Like /etc with `system.etc.overlay`: build one image (erofs) instead of a directory with 20,000
links, and mount it. Estimated for a desktop, not built: ~0.4 instead of ~0.75 s per package change.
- Nix' work after the build, 316 ms, grows with the number of entries (~12 µs each): ~70 ms would
  be left. `build-env` wouldn't create links: maybe 40-60 instead of 112 ms.
- Nix' work before the build, 230 ms, stays: the build still needs every package as an input.

Why not:
- `postBuild` (GLib schemas, MIME database, Info directory) and any module's `extraSetup` read and
  write the merged directory.
- `/run/current-system/sw` is in every `PATH`. Something would have to mount the image at boot, and
  replace it under running programs at every switch.
- Older generations, and tools looking into a system that isn't running (`nixos-enter`,
  `nix store diff-closures`), would find an image instead of files.
- It isn't the same system anymore, which is what the other options guarantee
  ([compatibility.md](compatibility.md)).
