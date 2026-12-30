"""The systemd-boot installer against nixpkgs' builder: the same ESP and XBOOTLDR after every step of
random histories (generations, profiles, settings, a boot partition someone changed).

    systemd-boot-fuzz.py <systemd-boot-builder.py> <nix> <nixos-build-helpers> [<histories>]

As root, or with `unshare -Urm`. TEST_SEED chooses the histories. Everything is in a tmpfs in a mount
namespace of its own, over /nix/var/nix/profiles in it.
"""

import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

TEMPLATE, NIX, OURS = Path(sys.argv[1]).read_text(), sys.argv[2], sys.argv[3]
HISTORIES = int(sys.argv[4]) if len(sys.argv) > 4 else 24
SEED = int(os.environ.get("TEST_SEED", 0))
PROFILES = Path("/nix/var/nix/profiles")
MARKER = "loader/.nixos-bootctl-update"


def script(path, text):
    path.write_text(f"#!{shutil.which('bash')}\n{text}")
    path.chmod(0o755)


class History:
    def __init__(self, seed):
        self.r = random.Random(seed)
        os.unshare(os.CLONE_NEWNS)
        subprocess.run(["mount", "--make-rprivate", "/"], check=True)
        self.dir = Path(tempfile.mkdtemp())
        self.mount(self.dir)
        for tree in ("theirs", "ours"):
            for partition in ("esp", "xbootldr"):
                (self.dir / tree / partition).mkdir(parents=True)
                self.mount(self.dir / tree / partition)
            # As `bootctl install` leaves it
            (self.dir / tree / "esp/loader").mkdir()
        (self.dir / "profiles").mkdir()
        subprocess.run(["mount", "--bind", self.dir / "profiles", PROFILES], check=True)
        self.store = self.dir / "store"
        self.store.mkdir()
        # Says that the boot loader is current, like bootctl
        (self.dir / "systemd/bin").mkdir(parents=True)
        script(self.dir / "systemd/bin/bootctl", """
            [[ -n ${SYSTEMD_VARLINK_LISTEN-} ]] || exit 0
            read -r -d '' _; printf '{"error":"io.systemd.System","parameters":{"errno":116}}\\0'
        """)
        script(self.dir / "check-mountpoints", "")
        self.systems, self.count = [], 0
        self.files = {kind: [self.file(kind) for _ in range(3)] for kind in ("kernel", "initrd", "tree")}
        self.secrets = self.store / "secrets-append"
        script(self.secrets, 'echo secret >> "$1"')
        self.with_secrets = self.r.random() < 0.1
        self.settings = {}
        self.extra = {}
        self.xbootldr = self.r.random() < 0.3
        self.change_settings()

    @staticmethod
    def mount(path):
        subprocess.run(["mount", "-t", "tmpfs", "-o", "size=20m", "tmpfs", path], check=True)

    def file(self, kind):
        """A file in the store: a store path itself, or in a directory"""
        self.count += 1
        path = self.store / f"{self.count:032d}-{kind}"
        if self.r.random() < 0.7:
            path.mkdir()
            path /= self.r.choice(["bzImage", kind, "a b"])
        path.write_bytes(self.r.randbytes(self.r.choice([0, 100, 70000])))
        return path

    def boot_json(self, toplevel, nested=False):
        r = self.r
        spec = {
            "init": f"{toplevel}/init", "kernel": str(r.choice(self.files["kernel"])),
            "initrd": str(r.choice(self.files["initrd"])), "label": r.choice(["26.11", "27.05.é (test)"]),
            "kernelParams": r.choice([[], ["quiet"], ["a=\"b c\"", "loglevel=4", "ü"]]),
            "system": "x86_64-linux", "toplevel": str(toplevel),
        }
        if self.with_secrets and r.random() < 0.1:
            spec["initrdSecrets"] = str(self.secrets)
        result = {"org.nixos.bootspec.v1": spec, "org.nixos.specialisation.v1": {}}
        if r.random() < 0.8:
            result["org.nixos.systemd-boot"] = {"sortKey": r.choice(["nixos", "z"])} | (
                {"devicetree": str(r.choice(self.files["tree"]))} if r.random() < 0.3 else {})
        if r.random() < 0.2:
            result["org.nixos.extra-initrd.v1"] = {"paths": ["/boot//x.cpio", "extra/y"][: r.randint(0, 2)]}
        for name in ["other", "x y"][: 0 if nested else r.choice([0, 0, 1, 2])]:
            result["org.nixos.specialisation.v1"][name] = self.system(nested=True, link=toplevel / "specialisation" / name)
        return result

    def system(self, nested=False, link=None):
        self.count += 1
        path = self.store / f"{self.count:032d}-nixos-system"
        path.mkdir()
        boot_json = self.boot_json(path, nested)
        (path / "boot.json").write_text(json.dumps(boot_json, ensure_ascii=self.r.random() < 0.2))
        if link:
            link.parent.mkdir(exist_ok=True)
            link.symlink_to(path)
        self.systems.append(path)
        return boot_json if nested else path

    def change_settings(self):
        r = self.r
        self.settings = {
            "timeout": r.choice(["5", "menu-force"]), "editor": r.choice(["1", ""]), "graceful": "",
            "consoleMode": r.choice(["keep", "max"]), "distroName": r.choice(["NixOS", "Nix OS é"]),
            "configurationLimit": r.choice(["0", "0", "2", "5"]), "rebootForBitlocker": r.choice(["", "", "1"]),
            "canTouchEfiVariables": r.choice(["1", ""]), "bootCountingTries": "3",
            "bootCounting": r.choice(["True", "False"]), "nixosDir": "/EFI/nixos",
        }
        self.extra = {n: r.randbytes(9).hex() for n in
                      r.sample(["efi/a/x.efi", "efi/a/b/y", "loader/entries/nixos-mine.conf", "z"], r.choice([0, 0, 1, 3]))}

    def generations(self):
        return list(PROFILES.glob("**/*-link"))

    def step(self):
        r, action = self.r, self.r.random()
        if action < 0.45 or not self.generations():
            profile = "system" if r.random() < 0.8 or not self.generations() else f"system-profiles/{r.choice(['test', 'a-1'])}"
            (PROFILES / profile).parent.mkdir(exist_ok=True)
            numbers = [int(m[1]) for g in self.generations() if (m := re.fullmatch(re.escape(str(PROFILES / profile)) + r"-(\d+)-link", str(g)))]
            number = max(numbers, default=r.choice([0, 7])) + r.choice([1, 1, 3])
            link = PROFILES / f"{profile}-{number}-link"
            link.symlink_to(self.system() if r.random() < 0.8 or not self.systems else r.choice(self.systems))
            (PROFILES / profile).unlink(missing_ok=True)
            (PROFILES / profile).symlink_to(link.name)
            if r.random() < 0.05:
                (link / "boot.json").unlink(missing_ok=True)
        elif action < 0.6:
            generations = self.generations()
            for link in r.sample(generations, r.randint(0, len(generations) - 1)):
                if os.readlink(re.sub(r"-\d+-link$", "", str(link))) != link.name:
                    link.unlink()
        elif action < 0.75:
            self.change_settings()
        elif action < 0.95:
            self.tamper()

    def tamper(self):
        """The same on both sides"""
        partition = "xbootldr" if self.xbootldr else "esp"
        roots = [self.dir / tree / partition for tree in ("theirs", "ours")]
        # (Not a directory of extra files: upstream's fails without it.)
        files = [p for p in self.tree("theirs") if p.startswith(partition) and self.tree("theirs")[p] is not None and ".extra-files" not in p]
        action = self.r.choice(["remove", "change", "change", "count", "add", "loader"])
        name = self.r.choice(files).split("/", 1)[1] if files else None
        entries = [f for f in files if re.search(r"/nixos-[0-9a-f]{64}.*\.conf$", f)]
        counted = self.r.choice(entries).split("/", 1)[1] if entries else None
        for root in roots:
            if action == "remove" and name:
                (root / name).unlink()
            elif action == "change" and counted:
                # Its name doesn't match anymore. With counters, an unchanged one gets another name.
                (root / counted).write_text("changed")
                (root / counted).rename(root / re.sub(r"(\+[^.]*)?\.conf$", "+1-2.conf", counted))
            elif action == "count" and counted:
                (root / counted).rename(root / re.sub(r"(\+[^.]*)?\.conf$", "+2-1.conf", counted))
            elif action == "add" and (root / "EFI/nixos").is_dir():
                for path in ["EFI/nixos/stray", "EFI/nixos/x.tmp", "loader/entries/nixos-stray.conf", "loader/entries/nixos-.conf",
                             "loader/entries/nixos-x.conf.old", "loader/entries/windows.conf", "loader/random-seed"]:
                    (root / path).write_text("stray")
                (root / "EFI/nixos/directory").mkdir(exist_ok=True)
        if action == "loader" and self.r.random() < 0.3:
            self.xbootldr = not self.xbootldr

    def tree(self, tree):
        """The files' contents and modes, directories as None"""
        root = self.dir / tree
        return {str(p.relative_to(root)): (oct(p.stat().st_mode), p.read_bytes()) if p.is_file() else None
                for p in sorted(root.glob("**/*")) if not str(p).endswith(MARKER)}

    def builder(self, tree, first_line):
        esp = self.dir / tree / "esp"
        boot = self.dir / tree / "xbootldr" if self.xbootldr else esp
        copy = self.dir / tree / "copy-extra-files"
        for i, (name, contents) in enumerate(self.extra.items()):
            (self.dir / f"extra{i}").write_text(contents)
        script(copy, "\n" + "\n".join(
            f"install -Dp {self.dir}/extra{i} {boot}/{name}; install -D /dev/null {boot}/EFI/nixos/.extra-files/{name}"
            for i, name in enumerate(self.extra)) + "\n")
        values = self.settings | {
            "python3": "", "nix": NIX, "systemd": self.dir / "systemd", "storeDir": self.store, "efiSysMountPoint": esp,
            "bootMountPoint": boot, "copyExtraFiles": copy, "checkMountpoints": self.dir / "check-mountpoints",
        }
        text = re.sub(r"@(\w+)@", lambda m: str(values[m[1]]), TEMPLATE)
        path = self.dir / tree / "builder"
        path.write_text(f"#!{sys.executable} -BS\n{first_line}\n" + text.split("\n", 1)[1])
        path.chmod(0o755)
        return path

    def install(self):
        fell_back = self.dir / "fell-back"
        fell_back.unlink(missing_ok=True)
        default = self.r.choice(self.systems) if self.r.random() < 0.2 else (PROFILES / "system").resolve() if (PROFILES / "system").exists() else self.systems[0]
        env = os.environ | {"TZ": self.r.choice(["UTC", "XXX-14", "XXX+12"])}
        marker = self.dir / "ours/esp" / MARKER
        if self.r.random() < 0.05:
            env["NIXOS_INSTALL_BOOTLOADER"] = "1"
        elif self.r.random() < 0.05:
            marker.unlink(missing_ok=True)
        expected = env.get("NIXOS_INSTALL_BOOTLOADER") == "1" or not marker.exists() or self.secrets_used()
        theirs = subprocess.run([self.builder("theirs", ""), default], env=env, capture_output=True, text=True)
        ours = subprocess.run([OURS, "systemd-boot", self.builder("ours", f"open({str(fell_back)!r}, 'w').close()"), default],
                              env=env, capture_output=True, text=True)
        for tree in ("theirs", "ours"):
            (self.dir / tree / "builder").unlink()
            (self.dir / tree / "copy-extra-files").unlink()
        assert theirs.returncode == ours.returncode == 0, f"theirs: {theirs}\nours: {ours}"
        assert theirs.stderr == ours.stderr or expected, f"theirs: {theirs.stderr}\nours: {ours.stderr}"
        a, b = self.tree("theirs"), self.tree("ours")
        assert a == b, "\n".join(f"{p}: theirs {a.get(p, 'missing')}, ours {b.get(p, 'missing')}" for p in sorted(a.keys() | b.keys())
                                 if a.get(p, "missing") != b.get(p, "missing"))[:3000]
        assert fell_back.exists() == expected, f"{'used' if fell_back.exists() else 'did not use'} upstream's builder: {ours}"
        return expected

    def secrets_used(self):
        limit = int(self.settings["configurationLimit"])
        def uses(boot_json):
            return "initrdSecrets" in boot_json["org.nixos.bootspec.v1"] or any(map(uses, boot_json["org.nixos.specialisation.v1"].values()))
        profiles = {}
        for link in self.generations():
            profile, number = re.fullmatch(r"(.*)-(\d+)-link", str(link)).groups()
            profiles.setdefault(profile, []).append((int(number), link))
        return any((link / "boot.json").exists() and uses(json.loads((link / "boot.json").read_text()))
                   for links in profiles.values() for _, link in sorted(links)[-limit:])


def run(seed):
    history, fell_back, steps = History(seed), 0, 12
    history.system()
    for step in range(steps):
        history.step()
        try:
            fell_back += history.install()
        except AssertionError as e:
            return f"history {seed}, step {step}: {e}"
    return steps, fell_back


if __name__ == "__main__":
    with ProcessPoolExecutor(min(4, os.cpu_count()), max_tasks_per_child=1) as pool:
        results = list(pool.map(run, range(SEED, SEED + HISTORIES)))
    failures = [r for r in results if isinstance(r, str)]
    print("\n".join(failures[:3]))
    if failures:
        sys.exit(f"{len(failures)} of {HISTORIES} histories failed")
    total, fell_back = (sum(r[i] for r in results) for i in (0, 1))
    assert fell_back < total / 2, "upstream's builder ran too often to test ours"
    print(f"{total} installations are the same, {total - fell_back} of them without upstream's builder")
