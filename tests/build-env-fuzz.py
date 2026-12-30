"""Compare `nixos-build-helpers build-env` with builder.pl on random package trees.

Usage: build-env-fuzz.py PERL BUILDER.PL NIXOS-BUILD-HELPERS ITERATIONS

BUILDER.PL is nixpkgs' source, whose @storeDir@ is replaced by a temporary store. The packages
use few names, so that they collide: files, directories and symlinks (to files, directories,
other packages, nothing) at the same paths, with different priorities, modes and contents,
propagated packages, single-file packages, paths builder.pl skips, and random options. Both
must fail, or write the same tree. Messages aren't compared.

TEST_SEED selects the cases. A failing case is reduced to the packages it needs and printed.
"""

import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

perl, builder, ours, iterations = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
rng = random.Random(int(os.environ.get("TEST_SEED", "0")))

NAMES = ["a", "b", "bin", "share", "x", "info", "dir", "log", "mime", "packages", "perllocal.pod",
         "nix-support", "propagated-build-inputs", ".hidden", "a b", "é", "dirs", "logs"]
LINKS = ["/bin", "/share", "/share/x", "/share/mime", "/a", "/a/b", "/x/a/b", "/shar", "/share/info", "/etc"]


def tree(depth: int, others: list[str]) -> dict:
    """name -> dict (directory), (mode, content) or a symlink's target"""
    entries = {}
    for name in rng.sample(NAMES, rng.choice([0, 1, 2, 3, 5]) if depth else rng.randint(1, 6)):
        r = rng.random()
        if r < 0.45 and depth < 4:
            entries[name] = tree(depth + 1, others)
        elif r < 0.75:
            entries[name] = (rng.choice([0o444, 0o444, 0o444, 0o555]), rng.choice(["1", "1", "1", "2", ""]))
        elif r < 0.95 and others:
            # into another package, at a path that may exist there
            entries[name] = rng.choice(others) + "".join("/" + rng.choice(NAMES[:6]) for _ in range(rng.randint(0, 3)))
        else:
            entries[name] = rng.choice(["/nonexistent", "a", "../a", "../../share", "."])
    return entries


def case(store: str) -> dict:
    paths = [f"{store}/{c * 32}-p{i}" for i, c in enumerate("0123456789"[: rng.randint(1, 6)])]
    packages = {}
    for i, p in enumerate(paths):
        packages[p] = (0o444, "single") if rng.random() < 0.03 else tree(0, paths[:i] + paths[i + 1:])
        if isinstance(packages[p], dict) and rng.random() < 0.25:
            propagated = " ".join(rng.sample(paths, rng.randint(1, len(paths))))
            packages[p]["nix-support"] = {"propagated-user-env-packages": (0o444, rng.choice(
                [propagated, propagated + "\n", f" {propagated}\n{paths[0]}\n", "", "\n"]))}
    chosen = rng.sample(paths, rng.randint(1, len(paths)))
    if rng.random() < 0.05:
        chosen.append(f"{store}/{'z' * 32}-missing")
    groups = [{"paths": [p], "priority": rng.choice([5, 5, 5, 4, 10, -1])} for p in chosen]
    if len(groups) > 1 and rng.random() < 0.3:  # several outputs of one package
        groups[0]["paths"] += groups.pop()["paths"]
    return {
        "packages": packages,
        "attrs": {
            "chosenOutputs": groups,
            "extraPrefix": rng.choice(["", "", "", "/prefix", "/a/b"]),
            "pathsToLink": rng.choice([["/"], ["/"], rng.sample(LINKS, rng.randint(1, 4))]),
            "ignoreCollisions": rng.random() < 0.35,
            "checkCollisionContents": rng.random() < 0.7,
            "ignoreSingleFileOutputs": rng.random() < 0.5,
            "extraPathsFrom": rng.sample(paths, rng.randint(1, len(paths))) if rng.random() < 0.15 else "",
            "manifest": rng.choice(["", "", "/some/manifest"]),
        },
    }


def write(path: Path, node) -> None:
    if isinstance(node, dict):
        path.mkdir()
        for name, child in node.items():
            write(path / name, child)
    elif isinstance(node, str):
        path.symlink_to(node)
    else:
        path.write_text(node[1])
        path.chmod(node[0])


def listing(root: Path) -> dict:
    res = {}
    for d, dirs, files in os.walk(root):
        for name in dirs + files:
            p = os.path.join(d, name)
            res[os.path.relpath(p, root)] = os.readlink(p) if os.path.islink(p) else "dir" if os.path.isdir(p) else "file"
    return res


def run(c: dict, store: Path) -> tuple[bool, dict, bool, dict, str]:
    shutil.rmtree(store, ignore_errors=True)
    store.mkdir()
    for p, node in c["packages"].items():
        write(Path(p), node)
    results = []
    for argv in ([perl, "-w", str(store.parent / "builder.pl")], [ours, "build-env"]):
        out = store.parent / "out"
        shutil.rmtree(out, ignore_errors=True)
        attrs = c["attrs"] | {"outputs": {"out": str(out)}}
        if attrs["extraPathsFrom"]:
            (store.parent / "extra").write_text("".join(p + "\n" for p in attrs["extraPathsFrom"]))
            attrs["extraPathsFrom"] = str(store.parent / "extra")
        (store.parent / "attrs.json").write_text(json.dumps(attrs))
        p = subprocess.run(argv, capture_output=True, env=os.environ | {
            "NIX_ATTRS_JSON_FILE": str(store.parent / "attrs.json"), "NIX_STORE": str(store)})
        results += [p.returncode == 0, listing(out) if p.returncode == 0 else {}]
        err = p.stderr.decode(errors="replace")
    return *results, err


def differs(c: dict, store: Path) -> bool:
    ok_a, a, ok_b, b, _ = run(c, store)
    return ok_a != ok_b or a != b


def reduce(c: dict, store: Path) -> dict:
    """Drop entries while the outputs still differ."""
    def candidates(node, path=()):
        if isinstance(node, dict):
            for name in list(node):
                yield path + (name,)
                yield from candidates(node[name], path + (name,))

    changed = True
    while changed:
        changed = False
        for path in list(candidates(c["packages"])):
            smaller = json.loads(json.dumps(c))  # (tuples become lists)
            smaller["packages"] = retuple(smaller["packages"])
            node = smaller["packages"]
            try:
                for name in path[:-1]:
                    node = node[name]
                del node[path[-1]]
            except (KeyError, TypeError):
                continue
            if differs(smaller, store):
                c, changed = smaller, True
    return c


def retuple(node):
    if isinstance(node, dict):
        return {k: retuple(v) for k, v in node.items()}
    return tuple(node) if isinstance(node, list) else node


failed = both_failed = 0
with tempfile.TemporaryDirectory() as d:
    store = Path(d, "store")
    Path(d, "builder.pl").write_text(Path(builder).read_text().replace("@storeDir@", str(store)))
    for i in range(iterations):
        c = case(str(store))
        ok_a, a, ok_b, b, _ = run(c, store)
        both_failed += not ok_a and not ok_b
        if ok_a != ok_b or a != b:
            failed += 1
            if failed <= 3:
                c = reduce(c, store)
                ok_a, a, ok_b, b, err = run(c, store)
                print(f"FAIL: case {i}: builder.pl {'succeeds' if ok_a else 'fails'}, ours {'succeeds' if ok_b else 'fails'}")
                print(json.dumps(c, indent=1, ensure_ascii=False).replace(str(store), "<store>"))
                for k in sorted(a.keys() | b.keys()):
                    if a.get(k) != b.get(k):
                        print(f"  {k}: {a.get(k)} vs. ours {b.get(k)}".replace(str(store), "<store>"))
                if not ok_b:
                    print("  ours: " + err[-600:].replace(str(store), "<store>"))
print(f"{iterations} cases, both builders reject {both_failed}; {failed} failures")
sys.exit(1 if failed else 0)
