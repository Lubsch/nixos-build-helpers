"""Notice when the machine distorts a measurement: low clocks, throttling, other programs.

A fixed loop on the fastest core is timed before and after every run. A run counts as disturbed if
the loop was slower than its best time so far, or if other programs kept cores busy. Settings
(governor, power supply) are only reported, never changed.
"""

import os
import time
from pathlib import Path

CPUS = Path("/sys/devices/system/cpu")
SLOWER = 1.15  # than the best loop
BUSY = 1.5  # cores in use by others


def read(path: Path) -> str:
    try:
        return path.read_text().strip()
    except OSError:
        return ""


def fastest_cpus() -> set[int]:
    """The CPUs with the highest maximum clock, of those we may use: hybrid CPUs have slower ones."""
    clock = {c: int(read(CPUS / f"cpu{c}/cpufreq/cpuinfo_max_freq") or 0) for c in os.sched_getaffinity(0)}
    return {c for c, f in clock.items() if f == max(clock.values())}


def busy_seconds() -> float:
    user, nice, system, idle, iowait, irq, softirq, steal = map(
        int, Path("/proc/stat").read_text().splitlines()[0].split()[1:9])
    return (user + nice + system + irq + softirq + steal) / os.sysconf("SC_CLK_TCK")


class Steady:
    def __init__(self):
        self.fast = fastest_cpus()
        self.loops: list[float] = []
        self.runs = self.disturbed = self.kept = 0
        for _ in range(5):  # let the clock ramp up, and find the best time
            self.probe()
        self.loops = self.loops[1:]

    def probe(self) -> bool:
        """Time the loop. Whether the machine is steady."""
        allowed = os.sched_getaffinity(0)
        os.sched_setaffinity(0, self.fast)
        busy, t0 = busy_seconds(), time.perf_counter()
        x = 0
        for i in range(2_000_000):
            x += i * i
        t = time.perf_counter() - t0
        others = (busy_seconds() - busy) / t - 1
        os.sched_setaffinity(0, allowed)
        self.loops.append(t)
        return t <= min(self.loops) * SLOWER and others < BUSY

    def measure(self, run, n: int) -> list:
        """`n` undisturbed results of `run()`, repeating disturbed runs up to `n` times. If there
        aren't enough, disturbed ones fill up, which `report` warns about."""
        good, bad = [], []
        while len(good) < n and len(good) + len(bad) < 2 * n:
            before = self.probe()
            result = run()
            (good if self.probe() and before else bad).append(result)
        self.runs += len(good) + len(bad)
        self.disturbed += len(bad)
        self.kept += n - len(good)
        return (good + bad)[:n]

    def conditions(self) -> dict:
        supplies = [p for p in Path("/sys/class/power_supply").glob("*") if read(p / "type") == "Mains"]
        return {"governor": read(CPUS / "cpu0/cpufreq/scaling_governor"),
                "profile": read(Path("/sys/firmware/acpi/platform_profile")),
                "mains": any(read(p / "online") == "1" for p in supplies) if supplies else None,
                "loop_best": min(self.loops), "loop_worst": max(self.loops),
                "runs": self.runs, "disturbed": self.disturbed, "disturbed_kept": self.kept}

    def report(self) -> str:
        c = self.conditions()
        power = {True: "mains", False: "BATTERY", None: "no battery"}[c["mains"]]
        text = (f"Machine: governor {c['governor'] or '?'}, profile {c['profile'] or '?'}, {power}; the fixed loop "
                f"took {c['loop_best'] * 1e3:.0f}–{c['loop_worst'] * 1e3:.0f} ms")
        if self.runs:
            text += f"; {self.disturbed} of {self.runs} runs disturbed"
        if self.kept:
            text += f"\nWARNING: {self.kept} disturbed runs are in the results. Don't compare these times."
        elif not self.runs and c["loop_worst"] > c["loop_best"] * SLOWER:
            text += "\nWARNING: the clock or load changed while measuring. Don't compare these times."
        return text
