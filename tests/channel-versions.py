"""Which versions of the code in upstream-code.nix the supported channels had, and which we don't know.

    nix run .#channel-versions -- [--cache DIR] [--json FILE]

Goes through every release of nixos-unstable since the current stable release branched off, and of
that stable release: their users may be on any of them. Downloads only the files that
lib/upstream-check.nix reads (a few MB, kept in --cache). Fails if there's an unknown version.

Not checked, as it needs an evaluation: patches of the packages whose version is checked.
"""

import argparse
import hashlib
import json
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BUCKET = "https://nix-releases.s3.amazonaws.com/?delimiter=/&prefix="
RELEASES = "https://releases.nixos.org/"
RAW = "https://raw.githubusercontent.com/NixOS/nixpkgs/"
# Where the versions of the packages are that upstream-code.nix lists versions of, and how the
# package that's used starts there, if there are several
PACKAGES = {
    "texinfo": (["pkgs/development/tools/misc/texinfo/packages.nix"], "texinfo7 = "),
    "glib": (["pkgs/development/libraries/glib/default.nix", "pkgs/by-name/gl/glib/package.nix"], ""),
    "libxml2": (["pkgs/development/libraries/libxml2/default.nix", "pkgs/by-name/li/libxml2/package.nix"], "    libxml2 = "),
    "shared-mime-info": (["pkgs/data/misc/shared-mime-info/default.nix", "pkgs/by-name/sh/shared-mime-info/package.nix"], ""),
}
PACKAGE_FILES = [f for files, _ in PACKAGES.values() for f in files]


def fetch(url: str) -> bytes | None:
    """The contents of a URL, None if it doesn't exist."""
    for attempt in range(5):
        try:
            with urllib.request.urlopen(url, timeout=30) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            error = e
        except OSError as e:
            error = e
        time.sleep(2**attempt)
    sys.exit(f"{url}: {error}")


def releases(prefix: str) -> list[str]:
    """The channel releases whose path starts with `prefix`, oldest first."""
    ns = "{http://s3.amazonaws.com/doc/2006-03-01/}"
    found, marker = [], ""
    while True:
        page = ET.fromstring(fetch(BUCKET + prefix + (f"&marker={marker}" if marker else "")))
        found += [p.text.rstrip("/") for p in page.iter(ns + "Prefix") if p.text != prefix]
        if page.findtext(ns + "IsTruncated") != "true":
            break
        marker = page.findtext(ns + "NextMarker")
    # nixos-27.05pre1155246.0a961f2ba865, nixos-26.11.3221.1fbe61b5b277: by the number of commits
    return sorted((r for r in found if re.search(r"(pre|\.)\d+\.[0-9a-f]+$", r)),
                  key=lambda r: int(re.search(r"(\d+)\.[0-9a-f]+$", r)[1]))


def supported() -> list[str]:
    # The version of nixos-unstable changes when a stable release branches off.
    versions = {tuple(map(int, m.groups())) for r in releases("nixos/unstable/nixos-")
                if (m := re.search(r"nixos-(\d+)\.(\d+)pre", r))}
    year, month = max(versions)
    stable = (year, 5) if month == 11 else (year - 1, 11)
    name = lambda v: f"{v[0]}.{v[1]:02}"
    return (releases(f"nixos/unstable/nixos-{name((year, month))}pre")
            + releases(f"nixos/{name(stable)}/nixos-{name(stable)}."))


def nix(*args: str) -> str:
    p = subprocess.run(["nix", "--extra-experimental-features", "nix-command flakes", *args], cwd=REPO,
                       stdout=subprocess.PIPE, text=True)
    if p.returncode:
        sys.exit(p.returncode)
    return p.stdout


def download(release: str, files: list[str], cache: Path) -> dict:
    """The files of a release, and the versions of PACKAGES in it."""
    root = cache / release.rsplit("/", 1)[1]
    if not (root / ".complete").exists():
        rev = fetch(f"{RELEASES}{release}/git-revision")
        if rev is None:
            sys.exit(f"{release} has no git-revision")
        rev = rev.decode().strip()
        for file in files + PACKAGE_FILES:
            if (content := fetch(f"{RAW}{rev}/{file}")) is not None:
                (root / file).parent.mkdir(parents=True, exist_ok=True)
                (root / file).write_bytes(content)
        (root / ".complete").write_text(rev)
    versions = {}
    for package, (candidates, start) in PACKAGES.items():
        found = [m[1] for f in candidates if (root / f).exists()
                 and (m := re.search(rf'{re.escape(start)}(?s:.*?)\bversion = "([^"]+)"', (root / f).read_text()))]
        if not found:
            sys.exit(f"{release}: no version of {package} in {candidates}: did it move? See PACKAGES.")
        versions[package] = found[0]
    return {"name": root.name, "root": str(root), "versions": versions, "rev": (root / ".complete").read_text()}


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--cache", type=Path, default=Path.home() / ".cache/nixos-build-helpers/channels")
    p.add_argument("--json", type=Path, help="also write the unknown versions to this file")
    a = p.parse_args()

    code = json.loads(nix("eval", "--json", "--file", "upstream-code.nix"))
    files = sorted({r["file"] for r in code["reimplemented"]} | {code["etcInlineContentMax"]["file"]}
                   | set(code["systemPathUses"]["files"]))
    names = supported()
    # The files to download may change, not only their contents
    cache = a.cache.resolve() / f"{hash_of(files)}"
    with ThreadPoolExecutor(16) as pool:
        found = list(pool.map(lambda r: download(r, files, cache), names))
    (cache / "releases.json").write_text(json.dumps(found))
    checked = json.loads(nix("eval", "--impure", "--json", "--expr", f"""
      import {REPO}/tests/channel-versions.nix {{
        lib = (builtins.getFlake "{REPO}").inputs.nixpkgs.lib;
        releases = {cache}/releases.json;
      }}"""))

    revs = {r["name"]: r["rev"] for r in found}
    unknown: dict[tuple, dict] = {}
    for release in checked:
        for piece in release["pieces"]:
            if piece["changed"]:
                key = (piece["what"], piece["hash"])
                u = unknown.setdefault(key, piece | {"releases": []})
                u["releases"].append(release["name"])
    print(f"{len(found)} releases, {found[0]['name']} … {found[-1]['name']}")
    for u in unknown.values():
        u["revs"] = [revs[r] for r in u["releases"]]
        print(f"\nUNKNOWN: {u['what']}" + (f": {u['hash']}" if u["hash"] else "")
              + f"\n  turns off: {', '.join(u['options'])}"
              + f"\n  in {len(u['releases'])} releases, {u['releases'][0]} … {u['releases'][-1]}"
              + f"\n  first: https://github.com/NixOS/nixpkgs/tree/{u['revs'][0]}")
    if a.json:
        a.json.write_text(json.dumps(list(unknown.values()), indent=1))
    if unknown:
        sys.exit(1)
    print("All versions are known.")


def hash_of(files: list[str]) -> str:
    return hashlib.sha256("\n".join(files + PACKAGE_FILES).encode()).hexdigest()[:12]


if __name__ == "__main__":
    main()
