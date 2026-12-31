"""Compare random configurations with nixpkgs (tests/generated.nix).

    nix run .#generated -- [--from SEED] [--count 96] [--jobs 2] [--nixpkgs FLAKE]

Uses the nix in PATH. Any 96 seeds in a row have every combination of options. Every seed gets its own nix process,
which needs ~1.5 GiB while it runs, --jobs of them at a time. Exits 1 if a seed fails, printing the
differences. To look at one: nix build -L .#tests.generated.seed-<n>
"""

import argparse
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from functools import partial


def build(args: list[str], seed: int) -> tuple[int, bool, str, float]:
    t0 = time.monotonic()
    p = subprocess.run(["nix", "build", "--no-link", "-L", f".#tests.generated.seed-{seed}", *args],
                       capture_output=True, text=True, errors="replace")
    return seed, p.returncode == 0, p.stderr, time.monotonic() - t0


def annotate(test: str, args: list[str], log: str) -> None:
    """Like .github/run-checks.sh, for .github/failures.sh."""
    rev = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
    flake = f"github:{os.environ['GITHUB_REPOSITORY']}/{rev}"
    message = " ".join(["nix build -L", *args, f"{flake}#tests.{test}"]) + "\n\n" + log
    message = message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    print(f"::error title={test}::{message}", flush=True)


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--from", dest="first", type=int, default=0, metavar="SEED")
    p.add_argument("--count", type=int, default=96)
    p.add_argument("--jobs", type=int, default=2)
    p.add_argument("--nixpkgs", help="another nixpkgs, e.g. github:NixOS/nixpkgs/nixos-unstable")
    a = p.parse_args()
    args = ["--override-input", "nixpkgs", a.nixpkgs] if a.nixpkgs else []
    failed = []
    with ThreadPoolExecutor(a.jobs) as pool:
        for seed, ok, log, seconds in pool.map(partial(build, args), range(a.first, a.first + a.count)):
            print(f"seed {seed}: {'ok' if ok else 'FAILED'} ({seconds:.0f} s)", flush=True)
            if not ok:
                failed.append(seed)
                lines = [l for l in log.splitlines() if l.startswith((f"test-generated-{seed}>", f"test-generated-{seed}.drv>")) and ", 0 differences" not in l]
                end = "\n".join(lines[-40:] or log.splitlines()[-15:])
                print(end, flush=True)
                if os.environ.get("GITHUB_ACTIONS"):
                    annotate(f"generated.seed-{seed}", args, end)
    print(f"{a.count} configurations, {len(failed)} failed{': ' + ' '.join(map(str, failed)) if failed else ''}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
