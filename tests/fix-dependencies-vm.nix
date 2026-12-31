# With fixDependencies, no unit or file in /etc changes when only packages do. Check that what looks
# for files in system.path only when it starts or is reloaded still finds those of a new package after a
# switch, as with nixpkgs, where the changed path restarts or reloads it: dbus, polkit, accounts-daemon.
{
  lib,
  testers,
  writeTextFile,
  symlinkJoin,
  runCommand,
  # services.dbus.implementation
  implementation,
}:
let
  file =
    destination: text:
    writeTextFile {
      name = baseNameOf destination;
      inherit destination text;
    };
  service = bus: ''
    [D-BUS Service]
    Name=org.nbh.${bus}
    Exec=/bin/false
    User=root
  '';
  package = symlinkJoin {
    name = "nbh-test-package";
    paths = [
      (file "/share/dbus-1/system-services/org.nbh.System.service" (service "System"))
      (file "/share/dbus-1/services/org.nbh.Session.service" (service "Session"))
      (file "/share/polkit-1/actions/org.nbh.test.policy" ''
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE policyconfig PUBLIC "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN"
          "http://www.freedesktop.org/standards/PolicyKit/1/policyconfig.dtd">
        <policyconfig>
          <action id="org.nbh.test">
            <description>test</description>
            <message>test</message>
            <defaults><allow_any>no</allow_any><allow_inactive>no</allow_inactive><allow_active>yes</allow_active></defaults>
          </action>
        </policyconfig>
      '')
      (file "/share/accountsservice/interfaces/org.nbh.Accounts.xml" ''
        <node>
          <interface name="org.nbh.Accounts">
            <annotation name="org.freedesktop.Accounts.VendorExtension" value="true"/>
            <property name="Test" type="s" access="readwrite"/>
          </interface>
        </node>
      '')
    ];
  };

  config = {
    services.dbus = { inherit implementation; };
    security.polkit.enable = true;
    services.accounts-daemon.enable = true;
    users.users.alice = {
      isNormalUser = true;
      linger = true;
    };
    specialisation.package.configuration.environment.systemPackages = [ package ];
    # Nothing those services look for
    specialisation.unrelated.configuration.environment.systemPackages = [
      package
      (runCommand "nbh-unrelated" { } "mkdir -p $out/bin; ln -s /bin/sh $out/bin/nbh-unrelated")
    ];
  };
in
testers.runNixOSTest {
  name = "nixos-build-helpers-fix-dependencies-${implementation}";
  nodes.machine = {
    imports = [
      config
      ../module.nix
    ];
    nixosBuildHelpers = {
      failOnUpstreamChanges = true;
      fixDependencies = true;
    };
  };
  # The same system without nixos-build-helpers
  nodes.reference = config;

  testScript = ''
    start_all()
    user = "busctl --machine=alice@ --user"
    found = {
        "dbus (system)": "busctl list --activatable --no-legend | grep org.nbh.System",
        "dbus (session)": f"{user} list --activatable --no-legend | grep org.nbh.Session",
        "polkit": "pkaction --action-id org.nbh.test",
        "accounts-daemon": "busctl introspect org.freedesktop.Accounts /org/freedesktop/Accounts/User1000 | grep org.nbh.Accounts",
    }
    def finds(m):
        return {name: m.execute(cmd)[0] == 0 for name, cmd in found.items()}

    results, base = {}, {}
    for m in (reference, machine):
        m.wait_for_unit("multi-user.target")
        m.wait_for_unit("user@1000.service")
        m.succeed("systemctl start polkit.service accounts-daemon.service")
        m.succeed(f"{user} list")
        base[m.name] = m.succeed("readlink -f /run/current-system").strip()
        assert not any(finds(m).values()), finds(m)
        # What fixDependencies is for: a package changes neither /etc nor the units
        etc = [m.succeed(f"readlink -f {base[m.name]}{s}/etc").strip() for s in ("", "/specialisation/package")]
        assert (etc[0] == etc[1]) == (m is machine), (
            f"{m.name}: /etc with and without the package:\n" + m.execute(f"diff -r {etc[0]} {etc[1]} 2>&1 | head -n 30")[1]
        )
        m.succeed(f"{base[m.name]}/specialisation/package/bin/switch-to-configuration test >&2")
        results[m.name] = finds(m)
    print("RESULT", results)
    # (nixpkgs misses some with dbus-broker)
    missed = [name for name, found in results["reference"].items() if found and not results["machine"][name]]
    assert not missed, missed

    # Nothing is restarted or reloaded for a package without such files
    def dbus_reloads():
        return int(machine.execute("journalctl -o cat _PID=1 | grep -cE '^Reloaded .*(D-Bus|dbus)'")[1])
    def polkit_reloads():
        return machine.execute("journalctl -o cat _PID=1 | grep -c '^Reloaded .*Authorization Manager'")[1]
    def state():
        ids = machine.succeed("systemctl show -P InvocationID polkit.service accounts-daemon.service")
        return ids, dbus_reloads(), polkit_reloads()
    before = state()
    assert before[1] >= 2, f"{before[1]} reloads for the package"
    out = machine.succeed(f"{base['machine']}/specialisation/unrelated/bin/switch-to-configuration test 2>&1")
    machine.succeed("command -v nbh-unrelated")
    assert state() == before, out
    # Removing the package is noticed too
    out = machine.succeed(f"{base['machine']}/bin/switch-to-configuration dry-activate 2>&1")
    assert "polkit.service" in out and "accounts-daemon.service" in out, out
    assert state() == before, "dry-activate restarted something"
    machine.succeed(f"{base['machine']}/bin/switch-to-configuration test >&2")
    assert not any(finds(machine).values()), finds(machine)

    # What isn't running isn't started
    machine.succeed("systemctl stop polkit.service accounts-daemon.service")
    out = machine.succeed(f"{base['machine']}/specialisation/package/bin/switch-to-configuration dry-activate 2>&1")
    assert "polkit.service" not in out and "accounts-daemon.service" not in out, out
  '';
}
