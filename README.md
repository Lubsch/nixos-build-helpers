# nixos-build-helpers

A NixOS module that makes `nixos-rebuild` faster. The parts of a system that are rebuilt on almost
every change (/etc, systemd units, `system.path`) are built by one Rust program instead of
bash, Perl and Python, with the [same output](docs/compatibility.md).

| change | iets: nixpkgs | all build options | nix: nixpkgs | all build options |
|---|---|---|---|---|
| edit a file in /etc | 2.6 s | 1.9 s | 5.8 s | 5.2 s |
| add a package | 5.2 s | 2.3 s | 8.4 s | 5.4 s |
| edit a service | 4.1 s | 2.0 s | 7.5 s | 5.2 s |
| change a kernel parameter | 1.8 s | 1.8 s | 5.0 s | 5.2 s |

Evaluation (~1 s with iets, ~5 s with nix; the options hardly change it) and build, on a small
desktop configuration with `system.etc.overlay`, on an i5-1235U. Medians of 4 to 9 runs, which
vary by ~5%, measured without `toplevel`. The last change touches neither /etc nor `system.path`, so
only `toplevel` can save something.
[More measurements](docs/design.md#builders-measurements).

## Installation

```nix
inputs.nixos-build-helpers = {
  url = "github:lubsch/nixos-build-helpers";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

```nix
{ inputs, config, ... }:
{
  imports = [ inputs.nixos-build-helpers.nixosModules.default ];

  nixosBuildHelpers = {
    etc = true;
    etcOverlay = config.system.etc.overlay.enable;
    systemdUnits = true;
    buildEnv = true;
    fixDependencies = true;
    fewerDerivations = true;
    toplevel = true;
  };
}
```

## Options

These build the same system, faster:

| option | |
|---|---|
| `etc` | builds `system.build.etc` |
| `etcOverlay` | builds /etc and its metadata image together (with `system.etc.overlay`), implies `etc` |
| `systemdUnits` | builds the system, user, initrd and nspawn units |
| `buildEnv` | builds `system.path`, including its `install-info` and `update-mime-database` runs |
| `fixDependencies` | /etc and units no longer depend on `system.path`, so a new package doesn't rebuild them. Services that were restarted on every package change only because of that (polkit, accounts-daemon) aren't anymore |
| `fewerDerivations` | fewer build steps between a change and the finished system |
| `toplevel` | builds the finished system, which every change rebuilds, with less overhead |

These make the switch itself faster, and change its behaviour in small ways. Read
[what they no longer do](docs/design.md#faster-switches) first:

| option | |
|---|---|
| `switchToConfiguration` | waits less for systemd, and leaves user managers alone that nothing changed for |
| `systemdBoot` | a systemd-boot installer that starts fewer processes |
| `wrappers` | keeps the setuid wrappers when they didn't change |

## Which nixpkgs

Any. An option is only used if nixos-build-helpers knows the code in your nixpkgs that it replaces.
Otherwise you get a warning, the option is off, and nixpkgs builds that part itself: slower, but
the same system. To have every option available, use the current stable release or a
`nixos-unstable` since then ([details](docs/compatibility.md#supported-nixpkgs)).

With `nixosBuildHelpers.failOnUpstreamChanges = true` it's an error instead. With
`allowUpstreamChanges = true` the option is used anyway, and its output may differ from nixpkgs'.

## More

- [Compatibility guarantee](docs/compatibility.md), and how it's tested
- [How each option works](docs/design.md)
- [Contributing](CONTRIBUTING.md): tests, updating nixpkgs, benchmarks, profiling
