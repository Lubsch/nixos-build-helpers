"""Find out where the time goes: in our builders, in a rebuild, and in its evaluation.

    nix run .#profile -- builders [--config desktop] [--overlay] [--only build-env ...]
    nix run .#profile -- rebuild  [--config desktop] [--overlay] [--scenario etc package unit]
    nix run .#profile -- eval     [--config desktop] [--overlay] [--scenario etc]
    nix run .#profile -- ... --flake /path/to/flake --name myhost

builders: Run each command of nixos-build-helpers on the inputs it gets in the system, outside of
          the sandbox: under callgrind (instructions per function) and strace (time per system
          call). Instruction counts hardly depend on the machine or its load, so they can be
          compared between commits; the wall time (median of --runs, on a fast core) is for scale.
rebuild:  Make a small change, like `bench rebuild`, and record when nix starts and finishes each
          derivation: which ones the build waits for, and how long nothing is being built.
eval:     Sample the evaluation of the system: which functions take the time.

Low clocks and other programs distort times (not instruction counts): see bench/steady.py.
All tools are pinned by flake.lock and need no privileges. Written to --out (profiles/<kind>):
callgrind.out (kcachegrind), strace.txt, trace.json (ui.perfetto.dev), eval.folded and eval.svg.
"""

import argparse
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

from bench import REPO, all_builders, expr, is_overlay, label, nix, system_args
from steady import Steady

COMMANDS = ["build-etc", "build-composefs-dump", "generate-units", "build-env", "install-info",
            "update-mime-database"]


def all_options(overlay: bool) -> dict:
    return all_builders(overlay) | {"fixDependencies": True, "fewerDerivations": True, "toplevel": True}


def structured_attrs(drv: str) -> dict:
    info = json.loads(nix("derivation", "show", drv))
    return next(iter(info.get("derivations", info).values()))["structuredAttrs"]


class Builders:
    """The commands with the inputs they get in a system: (argv, environment) writing to `work`."""

    def __init__(self, a, overlay: bool, exe: str, work: Path):
        self.exe, self.work = exe, work
        sysexpr = expr("bench/system.nix", system_args(a, a.variant, all_options(overlay)), wrap="""
          (let c = {}.config; in builtins.mapAttrs (_: d: d.drvPath) {{
            etc = c.system.build.etc;
            units = c.environment.etc."systemd/system".source;
            path = c.system.build.systemPath or c.system.path;
          }})""")
        self.drvs = json.loads(nix("eval", "--json", *sysexpr))
        # Builds their inputs too, and gives the Info and MIME files of system.path
        outs = nix("build", "--no-link", "--print-out-paths", *[d + "^out" for d in self.drvs.values()]).split()
        self.path = next(o for o in outs if o.endswith("-system-path"))
        tools = nix("build", "--no-link", "--print-out-paths", *expr("bench/package.nix", {"variant": "tools"})).split()
        self.tool = lambda name: next(f"{t}/bin/{name}" for t in tools if Path(t, "bin", name).exists())
        self.smi_version = nix("eval", "--raw", *expr("bench/package.nix", {"variant": "tools"}, ".smiVersion")).strip()

    def attrs(self, which: str) -> dict:
        attrs = structured_attrs(self.drvs[which])
        out = self.work / "out"
        attrs["outputs"] = {o: str(out if o == "out" else self.work / o) for o in attrs.get("outputs", {"out": ""})}
        file = self.work / "attrs.json"
        file.write_text(json.dumps(attrs))
        return {"NIX_ATTRS_JSON_FILE": str(file), "out": str(out), "files": str(self.work / "files")}

    def prepare(self) -> None:
        """Remove what a run wrote."""
        for name in ["out", "files", "mime", "dir"]:
            p = self.work / name
            shutil.rmtree(p) if p.is_dir() else p.unlink(missing_ok=True)
        if self.command == "update-mime-database":
            (self.work / "mime/packages").mkdir(parents=True)  # (not copytree: the store's are read-only)
            for f in Path(self.path, "share/mime/packages").iterdir():
                shutil.copyfile(f, self.work / "mime/packages" / f.name)

    def setup(self, command: str) -> tuple[list[str], dict]:
        self.command = command
        env = {k: v for k, v in os.environ.items() if not k.startswith(("LC_", "LANG"))}
        argv = [self.exe, command]
        if command in ("build-etc", "build-composefs-dump"):
            env |= self.attrs("etc")
        elif command == "generate-units":
            env |= self.attrs("units")
        elif command == "build-env":
            env |= self.attrs("path")
        elif command == "install-info":
            info = sorted(str(p) for p in Path(self.path, "share/info").glob("*.info*"))
            argv += [self.tool("install-info"), str(self.work / "dir"), *info]
        elif command == "update-mime-database":
            env["PKGSYSTEM_ENABLE_FSYNC"] = "0"
            argv += [self.tool("update-mime-database"), self.smi_version, str(self.work / "mime")]
        return argv, env

    def run(self, argv: list[str], env: dict) -> float:
        self.prepare()
        t0 = time.perf_counter()
        res = subprocess.run(argv, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        if res.returncode:
            sys.exit(f"{' '.join(argv)[:200]} failed:\n{res.stderr[-2000:]}")
        return time.perf_counter() - t0


def callgrind_functions(file: Path, top: int) -> tuple[int, list[tuple[str, int]]]:
    """Total instructions, and the functions with the most of their own."""
    text = subprocess.run(["callgrind_annotate", "--threshold=100", file], check=True, text=True,
                          stdout=subprocess.PIPE).stdout
    total = int(re.search(r"^ *([\d,]+) .*PROGRAM TOTALS", text, re.M)[1].replace(",", ""))
    functions: dict[str, int] = {}
    for m in re.finditer(r"^ *([\d,]+) \([ \d.]+%\)  \S*?:(.+?)(?: \[[^]]*\])?$", text, re.M):
        name = re.sub(r"::h[0-9a-f]{16}|'\d+$", "", m[2])
        functions[name] = functions.get(name, 0) + int(m[1].replace(",", ""))
    return total, sorted(functions.items(), key=lambda x: -x[1])[:top]


def syscalls(file: Path) -> tuple[int, float, list[tuple[str, int, float]]]:
    """Calls and seconds in total and per system call, of `strace -T` output."""
    calls: dict[str, list[float]] = {}
    for line in file.read_text(errors="replace").splitlines():
        if m := re.match(r"(?:\d+ +)?(?:<\.\.\. )?(\w+)[( ].*<([\d.]+)>$", line):
            calls.setdefault(m[1], []).append(float(m[2]))
    rows = sorted(((n, len(ts), sum(ts)) for n, ts in calls.items()), key=lambda r: -r[2])
    return sum(r[1] for r in rows), sum(r[2] for r in rows), rows


def profile_builders(a, overlay: bool, out: Path, steady: Steady) -> list[dict]:
    exe = nix("build", "--no-link", "--print-out-paths",
              *expr("bench/package.nix", {"variant": "current", "debug": True})).strip() + "/bin/nixos-build-helpers"
    work = Path(tempfile.mkdtemp(prefix="nbh-profile-"))  # like the benchmark
    b = Builders(a, overlay, exe, work)
    rows = []
    for command in a.only or COMMANDS:
        if command == "build-composefs-dump" and not overlay:
            continue
        argv, env = b.setup(command)
        d = out / command
        d.mkdir()
        # They're single-threaded: on a fast core, not on whichever is free
        pinned = ["taskset", "-c", ",".join(map(str, sorted(steady.fast))), *argv]
        for _ in range(2):  # warm the caches
            b.run(pinned, env)
        wall = statistics.median(steady.measure(lambda: b.run(pinned, env), a.runs))
        b.run(["valgrind", "--tool=callgrind", f"--callgrind-out-file={d / 'callgrind.out'}", *argv], env)
        b.run(["strace", "-f", "-T", "-o", str(d / "strace.txt"), *argv], env)
        total, functions = callgrind_functions(d / "callgrind.out", a.top)
        ncalls, _, by_call = syscalls(d / "strace.txt")
        rows.append({"command": command, "wall": wall, "instructions": total, "syscalls": ncalls,
                     "functions": functions, "by_syscall": by_call})
    b.command = ""
    b.prepare()
    shutil.rmtree(work)

    print(f"\n| command ({label(a, overlay)}) | wall time | instructions | system calls |")
    print("|---|---|---|---|")
    for r in rows:
        print(f"| {r['command']} | {r['wall'] * 1e3:.1f} ms | {r['instructions'] / 1e6:.1f} M | {r['syscalls']} |")
    for r in rows:
        print(f"\n{r['command']}: instructions by function, then system calls by time under strace (relative only)")
        for name, n in r["functions"]:
            print(f"  {n / r['instructions']:6.1%}  {name[:110]}")
        traced = sum(t for _, _, t in r["by_syscall"]) or 1
        for name, n, t in r["by_syscall"][:a.top]:
            print(f"  {t / traced:6.1%}  {name} ({n} calls)")
    return rows


def timed_build(argv: list[str]) -> tuple[float, list[dict]]:
    """Run a build with --log-format internal-json: its duration and the derivations it built,
    with start and end (seconds since the build started)."""
    t0 = time.perf_counter()
    p = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    running, built, tail = {}, [], []
    for line in p.stderr:
        now = time.perf_counter() - t0
        if not line.startswith("@nix "):
            tail.append(line)
            continue
        e = json.loads(line[5:])
        if e["action"] == "start" and e.get("type") == 105:  # actBuild
            name = re.sub(r"^/nix/store/[a-z0-9]{32}-|\.drv$", "", e["fields"][0])
            running[e["id"]] = {"name": name, "drv": e["fields"][0], "start": now}
        elif e["action"] == "stop" and e["id"] in running:
            built.append(running.pop(e["id"]) | {"end": now})
        elif e["action"] == "msg":
            tail.append(e.get("raw_msg", e["msg"]) + "\n")
    if p.wait():
        sys.exit(f"{' '.join(argv)[:200]} failed:\n{''.join(tail[-20:])}")
    return time.perf_counter() - t0, sorted(built, key=lambda x: x["start"])


def waited_for(built: list[dict]) -> list[dict]:
    """The chain of builds that determined the end: from the last one, each time the one that
    finished last before it started."""
    chain = []
    cur = max(built, key=lambda b: b["end"], default=None)
    while cur:
        chain.append(cur)
        before = [b for b in built if b["end"] <= cur["start"] + 1e-3 and b is not cur]
        cur = max(before, key=lambda b: b["end"], default=None)
    return chain[::-1]


def profile_rebuild(a, overlay: bool, out: Path, steady: Steady) -> list[dict]:
    top = ".config.system.build.toplevel"
    options = {} if a.variant == "upstream" else all_options(overlay)
    rows, trace = [], []
    for pid, scenario in enumerate(a.scenario):
        def args():
            return system_args(a, a.variant, options, scenario=scenario, salt=uuid.uuid4().hex)
        nix("build", "--no-link", *expr("bench/system.nix", args(), top))  # everything unchanged

        def run():
            drv = nix("eval", "--raw", *expr("bench/system.nix", args(), top + ".drvPath"))
            return timed_build(["nix", "build", "--no-link", "--log-format", "internal-json", drv + "^out"])
        runs = steady.measure(run, a.runs)
        # The run with the median duration, not an average: the builds have to fit together
        total, built = sorted(runs, key=lambda r: r[0])[len(runs) // 2]
        chain = waited_for(built)
        busy, last = 0.0, 0.0
        for b in built:
            busy += max(0.0, b["end"] - max(b["start"], last))
            last = max(last, b["end"])
        rows.append({"scenario": scenario, "total": total, "idle": total - busy, "built": built,
                     "totals": sorted(r[0] for r in runs)})

        print(f"\n{scenario} ({label(a, overlay)}, {a.variant}): {total:.2f} s, {len(built)} derivations, "
              f"{total - busy:.2f} s with none being built (runs: {', '.join(f'{r[0]:.2f}' for r in sorted(runs, key=lambda r: r[0]))} s)")
        print("| waited for | start | duration |\n|---|---|---|")
        for b in chain:
            print(f"| {b['name']} | {b['start']:.2f} s | {(b['end'] - b['start']) * 1e3:.0f} ms |")
        rest = [b for b in built if b not in chain]
        if rest:
            print("in parallel: " + ", ".join(f"{b['name']} ({(b['end'] - b['start']) * 1e3:.0f} ms)" for b in rest))
        trace.append({"ph": "M", "name": "process_name", "pid": pid, "args": {"name": scenario}})
        lanes: list[float] = []  # overlapping builds go on different tracks
        for b in built:
            lane = next((i for i, end in enumerate(lanes) if end <= b["start"]), len(lanes))
            lanes[lane:lane + 1] = [b["end"]]
            trace.append({"ph": "X", "name": b["name"], "pid": pid, "tid": lane, "ts": b["start"] * 1e6,
                          "dur": (b["end"] - b["start"]) * 1e6, "args": {"drv": b["drv"]}})
    (out / "trace.json").write_text(json.dumps({"traceEvents": trace}))
    return rows


def profile_eval(a, overlay: bool, out: Path, steady: Steady) -> list[dict]:
    options = {} if a.variant == "upstream" else all_options(overlay)
    folded = out / "eval.folded"
    args = system_args(a, a.variant, options, scenario=a.scenario[0], salt=uuid.uuid4().hex)
    e = expr("bench/system.nix", args, ".config.system.build.toplevel.drvPath")
    if a.nix == "iets":
        env = os.environ | {"IETS_PROFILE": "eval", "IETS_PROFILE_TO": str(folded), "IETS_PROFILE_HZ": "997"}
        res = subprocess.run(["iets", "eval", "--no-cache", "--raw", *e], env=env, stdout=subprocess.DEVNULL,
                             stderr=subprocess.PIPE, text=True)
        if res.returncode:
            sys.exit(f"iets eval failed:\n{res.stderr}")
    else:
        nix("eval", "--raw", "--no-eval-cache", "--option", "eval-profiler", "flamegraph",
            "--option", "eval-profile-file", str(folded), "--option", "eval-profiler-frequency", "997", *e, client=a.nix)
    with open(out / "eval.svg", "w") as svg:
        subprocess.run(["inferno-flamegraph", "--minwidth", "0.1", str(folded)], check=True, stdout=svg, stderr=subprocess.DEVNULL)

    # Inclusive: the share of samples with a file of ours, or a function, anywhere on the stack
    total, by_file = 0, {}
    for line in folded.read_text(errors="replace").splitlines():
        stack, n = line.rsplit(" ", 1)
        total += int(n)
        for f in {m[1] for m in re.finditer(r"([^;:]+\.nix):\d+", stack)}:
            f = re.sub(r"^.*/nix/store/[a-z0-9]{32}-[^/]*/|^" + re.escape(str(REPO)) + "/", "", f)
            by_file[f] = by_file.get(f, 0) + int(n)
    print(f"\n| file on the stack ({label(a, overlay)}, {a.variant}, {a.nix}) | share of the evaluation |\n|---|---|")
    for f, n in sorted(by_file.items(), key=lambda x: -x[1])[:a.top * 2]:
        print(f"| {f} | {n / total:.1%} |")
    return [{"by_file": by_file, "total": total}]


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("kind", choices=["builders", "rebuild", "eval"])
    p.add_argument("--config", default="desktop", help="tests/configs.nix or bench/configs")
    p.add_argument("--overlay", action="store_true", help="with system.etc.overlay")
    p.add_argument("--flake", help="profile <flake>#nixosConfigurations.<name> instead")
    p.add_argument("--name")
    p.add_argument("--variant", choices=["current", "upstream"], default="current", help="rebuild, eval")
    p.add_argument("--scenario", nargs="+", choices=["etc", "package", "unit", "kernel"],
                   default=["etc", "package", "unit", "kernel"])
    p.add_argument("--only", nargs="+", choices=COMMANDS, help="builders: only these commands")
    p.add_argument("--runs", type=int, help="wall times: 10 (builders), 5 (rebuild)")
    p.add_argument("--top", type=int, default=8, help="rows per table")
    p.add_argument("--nix", default="nix", help="eval: the evaluator, nix or iets")
    p.add_argument("--out", type=Path, default=REPO / "profiles")
    a = p.parse_args()
    a.previous_rev = None
    a.runs = a.runs or {"builders": 10, "rebuild": 5, "eval": 1}[a.kind]
    if a.kind == "builders" and a.variant == "upstream":
        p.error("builders profiles nixos-build-helpers' commands")
    overlay = is_overlay(a)
    out = (a.out / a.kind).resolve()
    if out.exists():
        if not (out / ".profile").exists():
            sys.exit(f"{out} exists and isn't from an earlier profile")
        shutil.rmtree(out)
    out.mkdir(parents=True)
    (out / ".profile").touch()
    steady = Steady()
    rows = {"builders": profile_builders, "rebuild": profile_rebuild, "eval": profile_eval}[a.kind](a, overlay, out, steady)
    print("\n" + steady.report())
    (out / "summary.json").write_text(json.dumps({"machine": steady.conditions(), "rows": rows}, indent=1))
    print(f"\nWritten to {out}", file=sys.stderr)


if __name__ == "__main__":
    main()
