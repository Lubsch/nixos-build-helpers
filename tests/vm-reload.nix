# switchToConfiguration doesn't reload the system manager if nothing it reads changed. Whether it's
# reloaded or not, a daemon-reload after a switch must not change anything systemd knows.
{
  testers,
  module ? ../module.nix,
}:
testers.runNixOSTest {
  name = "nixos-build-helpers-reload";
  nodes.machine =
    { pkgs, lib, ... }:
    {
      imports = [ module ];
      nixosBuildHelpers = {
        failOnUpstreamChanges = true;
        switchToConfiguration = true;
        # Otherwise dbus' units change with every specialisation's system.path
        fixDependencies = true;
      };
      systemd.services.nbh-test = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = "true";
      };
      systemd.services.nbh-breaks = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = "test ! -e /run/nbh-break";
      };
      specialisation = lib.mapAttrs (_: configuration: { inherit configuration; }) {
        etc.environment.etc.nbh-test.text = "1";
        unit.systemd.services.nbh-new.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/true";
        dropIn.systemd.services.nbh-test.environment.CHANGED = "1";
        settings.systemd.settings.Manager.DefaultTimeoutStopSec = "42s";
        fstab.virtualisation.fileSystems."/nbh" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "noauto" ];
        };
        # A generator we don't know, reading a file in /etc
        generator = {
          systemd.generators.nbh = pkgs.writeShellScript "nbh-generator" ''
            read -r name < /etc/nbh-test && printf '[Service]\nExecStart=/bin/true\n' > "$1/nbh-$name.service"
          '';
          environment.etc.nbh-test.text = "generated1\n";
        };
        generatorInput = {
          systemd.generators.nbh = pkgs.writeShellScript "nbh-generator" ''
            read -r name < /etc/nbh-test && printf '[Service]\nExecStart=/bin/true\n' > "$1/nbh-$name.service"
          '';
          environment.etc.nbh-test.text = "generated2\n";
        };
        failing.system.activationScripts.nbh-fail.text = "kill -9 $PPID";
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    base = machine.succeed("readlink -f /run/current-system").strip()

    def known():
        """What systemd knows of its units that comes from files, as {(unit, property): value}"""
        properties = "Id,Names,LoadState,FragmentPath,DropInPaths,SourcePath,NeedDaemonReload,Requires,Wants,After,Before,ExecStart,Environment,TimeoutStopUSec"
        result = {}
        for block in machine.succeed(f"systemctl show '*' --no-pager -p {properties}").split("\n\n"):
            unit = dict(line.split("=", 1) for line in block.strip().splitlines())
            for name, value in unit.items():
                # Sets, in any order. (ExecStart also has when it last ran.)
                in_order = name in ("ExecStart", "Environment", "DropInPaths")
                result[unit["Id"], name] = value.split(" ; start_time=")[0] if in_order else set(value.split())
        for command in ["systemctl list-unit-files --no-legend --no-pager", "systemctl show-environment",
                        "systemctl show -p DefaultTimeoutStopUSec"]:
            result[command, ""] = machine.succeed(command)
        return result

    def switch(name, reloads, command="{}", succeeds=True):
        cursor = machine.succeed("journalctl --show-cursor -n0 -q | sed -n 's/^-- cursor: //p'").strip()
        system = f"{base}/specialisation/{name}" if name else base
        run = command.format(f"{system}/bin/switch-to-configuration test")
        machine.succeed(run) if succeeds else machine.fail(run)
        machine.succeed("journalctl --sync")
        log = machine.succeed(f"journalctl --after-cursor='{cursor}' _PID=1 -o cat")
        assert ("Reloading finished" in log) == reloads, f"{name or 'base'}: expected {reloads=}:\n{log}"

    def nothing_to_reload(name):
        before = known()
        machine.succeed("systemctl daemon-reload")
        after = known()
        changes = {k: (before.get(k), after.get(k)) for k in before.keys() | after.keys() if before.get(k) != after.get(k)}
        assert not changes, f"{name}: a reload changes {changes}"

    def load_state(unit):
        return machine.succeed(f"systemctl show -P LoadState {unit}").strip()

    # Units a reload finds are only comparable once it did
    machine.succeed("systemctl daemon-reload")

    for name, reloads in [
        (None, False), ("etc", False), (None, False), ("unit", True), ("dropIn", True), (None, True),
        ("settings", True), ("fstab", True), ("generator", True), ("generatorInput", True), ("etc", True),
        (None, False),
    ]:
        with subtest(f"switch to {name or 'base'}: {reloads=}"):
            switch(name, reloads)
            assert machine.succeed("readlink -f /run/current-system").strip() == machine.succeed(
                f"readlink -f {base}/{'specialisation/' + name if name else ""}").strip()
            assert (load_state("nbh-new.service") == "loaded") == (name == "unit")
            assert (load_state("nbh.mount") == "loaded") == (name == "fstab")
            assert (load_state("nbh-generated1.service") == "loaded") == (name == "generator")
            assert (load_state("nbh-generated2.service") == "loaded") == (name == "generatorInput")
            nothing_to_reload(name)

    with subtest("failed and stopped services are started again without a reload"):
        machine.succeed("touch /run/nbh-break")
        machine.fail("systemctl restart nbh-breaks.service")
        machine.succeed("systemctl is-failed nbh-breaks.service", "rm /run/nbh-break", "systemctl stop nbh-test.service")
        switch(None, False)
        machine.succeed("systemctl is-active nbh-breaks.service nbh-test.service")
        assert machine.succeed("systemctl --failed --no-legend") == ""

    with subtest("a unit added, changed and removed at run time"):
        unit = "/run/systemd/system/nbh-runtime.service"
        machine.succeed(f"mkdir -p /run/systemd/system; printf '[Service]\\nExecStart=/bin/true\\n' > {unit}")
        switch("etc", True)
        nothing_to_reload("added")
        switch(None, False)
        # Written elsewhere, with an old mtime
        machine.succeed(f"printf '[Service]\\nExecStart=/bin/false\\n' > /run/new; touch -d 2001-01-01 /run/new; mv /run/new {unit}")
        switch("etc", True)
        nothing_to_reload("changed")
        machine.succeed(f"rm {unit}")
        switch(None, True)
        nothing_to_reload("removed")

    with subtest("after a switch that was killed during the activation"):
        switch("failing", False, succeeds=False)
        machine.succeed("test -e /run/nixos/daemon-reload-pending")
        switch(None, True)
        machine.fail("test -e /run/nixos/daemon-reload-pending")
        nothing_to_reload("interrupted")
  '';
}
