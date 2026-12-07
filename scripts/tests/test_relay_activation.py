import argparse
import configparser
import contextlib
import importlib.util
import io
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
POLICY = ROOT / "relay/server/policy-rc.d"
ACTIVATION = ROOT / "relay/server/config-activation.sh"


class RelayProvisioningTests(unittest.TestCase):
    def test_haproxy_orders_nftables_without_a_stop_propagating_dependency(self):
        unit = configparser.ConfigParser(interpolation=None)
        unit.read(ROOT / "relay/server/haproxy-maintenance.conf")
        self.assertIn("nftables.service", unit["Unit"]["Wants"].split())
        self.assertIn("nftables.service", unit["Unit"]["After"].split())
        for directive in ("Requires", "BindsTo", "PartOf", "StopPropagatedFrom"):
            self.assertNotIn(
                "nftables.service", unit["Unit"].get(directive, "").split()
            )

    def test_nftables_stop_preserves_existing_firewall_tables(self):
        lines = (
            (ROOT / "relay/server/nftables-maintenance.conf").read_text().splitlines()
        )
        self.assertEqual(
            [line for line in lines if line.startswith("ExecStop=")],
            ["ExecStop=", "ExecStop=/usr/bin/true"],
        )

    def test_boot_recovery_is_ordered_after_the_relay_services(self):
        unit = configparser.ConfigParser(interpolation=None)
        unit.read(ROOT / "relay/server/remote-coder-relay-maintenance-recover.service")
        expected = {
            "nftables.service",
            "ssh.service",
            "tinyproxy.service",
            "haproxy.service",
            "remote-coder-relay-hosts.service",
        }
        self.assertTrue(expected <= set(unit["Unit"]["Wants"].split()))
        self.assertTrue(expected <= set(unit["Unit"]["After"].split()))
        self.assertEqual(
            unit["Service"]["ExecStart"],
            "/usr/local/lib/remote-coder-relay/maintenance-recover --watch",
        )
        self.assertEqual(unit["Install"]["WantedBy"], "multi-user.target")
        self.assertEqual(unit["Unit"]["StartLimitIntervalSec"], "0")
        self.assertEqual(unit["Service"]["Restart"], "on-failure")
        self.assertEqual(unit["Service"]["RestartSec"], "10s")
        watcher = configparser.ConfigParser(interpolation=None)
        watcher.read(ROOT / "relay/server/remote-coder-relay-maintenance-recover.path")
        self.assertEqual(
            watcher["Path"]["PathExists"],
            "/var/lib/remote-coder-relay/maintenance.json",
        )
        self.assertEqual(
            watcher["Path"]["Unit"], "remote-coder-relay-maintenance-recover.service"
        )

    def test_daily_maintenance_checks_for_updates_and_never_catches_up(self):
        service = configparser.ConfigParser(interpolation=None)
        service.read(ROOT / "relay/server/remote-coder-relay-maintenance.service")
        timer = configparser.ConfigParser(interpolation=None)
        timer.read(ROOT / "relay/server/remote-coder-relay-maintenance.timer")
        self.assertNotIn("ConditionPathExists", service["Unit"])
        self.assertEqual(
            service["Service"]["ExecStart"],
            "/usr/local/lib/remote-coder-relay/maintenance-prepare",
        )
        self.assertEqual(
            timer["Timer"]["OnCalendar"], "*-*-* 06:33:00 Europe/Stockholm"
        )
        self.assertEqual(timer["Timer"]["AccuracySec"], "1s")
        self.assertEqual(timer["Timer"]["Persistent"], "false")
        self.assertEqual(
            timer["Timer"]["Unit"], "remote-coder-relay-maintenance.service"
        )

    def test_host_identity_survives_a_bonjour_rename(self):
        maintainer = types.ModuleType("maintainer_config")
        maintainer.load = dict
        maintainer.path = lambda: Path("/unused/maintainer.json")
        spec = importlib.util.spec_from_file_location(
            "relay_fixture", ROOT / "scripts/relay.py"
        )
        relay = importlib.util.module_from_spec(spec)
        with patch.dict(sys.modules, {"maintainer_config": maintainer}):
            spec.loader.exec_module(relay)
        names = {"HostName": "studio\n", "LocalHostName": "studio-2\n"}

        def scutil(command, **_):
            value = names.get(command[2], "")
            return subprocess.CompletedProcess(command, 0 if value else 1, value, "")

        with (
            patch.object(relay.sys, "platform", "darwin"),
            patch.object(relay.subprocess, "run", side_effect=scutil),
        ):
            self.assertEqual(relay.this_host(), "studio")
            del names["HostName"]
            self.assertEqual(relay.this_host(), "studio-2")

    def test_provisioning_transports_the_policy_and_activation_owner(self):
        maintainer = types.ModuleType("maintainer_config")
        maintainer.load = dict
        maintainer.path = lambda: Path("/unused/maintainer.json")
        spec = importlib.util.spec_from_file_location(
            "relay_fixture", ROOT / "scripts/relay.py"
        )
        relay = importlib.util.module_from_spec(spec)
        with patch.dict(sys.modules, {"maintainer_config": maintainer}):
            spec.loader.exec_module(relay)
        layout = {
            "server": {
                "provisioner": "fixture",
                "address": "192.0.2.1",
                "certificateName": "relay.test",
            },
            "hosts": {"fixture": {"port": 20001, "target": "fixture.relay.test"}},
        }
        with (
            patch.object(relay, "topology", return_value=layout),
            patch.object(relay, "this_host", return_value="fixture"),
            patch.object(
                relay,
                "server_secrets",
                return_value=(b"key", b"certificate", "credential"),
            ),
            patch.object(relay, "tracked_tunnel_keys", return_value={}),
            patch.object(relay, "spki_sha256", return_value="pin"),
            patch.object(relay, "admin_ssh", return_value=b"") as transport,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            relay.provision(argparse.Namespace())
        with tarfile.open(
            fileobj=io.BytesIO(transport.call_args.kwargs["input"])
        ) as archive:
            self.assertEqual(
                archive.extractfile("policy-rc.d").read(), POLICY.read_bytes()
            )
            self.assertEqual(
                archive.extractfile("config-activation.sh").read(),
                ACTIVATION.read_bytes(),
            )
            for name in (
                "maintenance-fence-check",
                "dpkg-maintenance.conf",
                "maintenance-firewall.nft",
                "maintenance-startup",
                "maintenance-recover",
                "maintenance-prepare",
                "maintenance_state.py",
                "maintenance_drain.py",
                "maintenance_updates.py",
                "haproxy-maintenance.conf",
                "nftables-maintenance.conf",
                "remote-coder-relay-maintenance-recover.service",
                "remote-coder-relay-maintenance-recover.path",
                "remote-coder-relay-maintenance.service",
                "remote-coder-relay-maintenance.timer",
            ):
                self.assertEqual(
                    archive.extractfile(name).read(),
                    (ROOT / "relay/server" / name).read_bytes(),
                )

        with (
            patch.object(relay, "topology", return_value=layout),
            patch.object(relay, "this_host", return_value="fixture"),
            patch.object(
                relay,
                "server_secrets",
                side_effect=AssertionError("stage reads secrets"),
            ),
            patch.object(relay, "admin_ssh", return_value=b"") as transport,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            relay.stage(argparse.Namespace())
        self.assertIn('bash "$d/stage.sh"', transport.call_args.args[1])
        with tarfile.open(
            fileobj=io.BytesIO(transport.call_args.kwargs["input"])
        ) as archive:
            self.assertNotIn("credential", archive.getnames())
            self.assertNotIn("relay.pem", archive.getnames())
            self.assertEqual(
                archive.extractfile("stage.sh").read(),
                (ROOT / "relay/server/stage.sh").read_bytes(),
            )


class RelayPolicyTests(unittest.TestCase):
    def test_staging_policy_does_not_change_unrelated_package_actions(self):
        for service, action in (
            ("nftables.service", "restart"),
            ("cron.service", "start"),
        ):
            with self.subTest(service=service, action=action):
                command = ["/bin/sh", str(POLICY), service, action]
                environment = os.environ.copy()
                environment.pop("REMOTE_CODER_RELAY_STAGE_PACKAGES", None)
                self.assertEqual(
                    subprocess.run(command, env=environment, check=False).returncode, 0
                )
                environment["REMOTE_CODER_RELAY_STAGE_PACKAGES"] = "1"
                self.assertEqual(
                    subprocess.run(command, env=environment, check=False).returncode,
                    101,
                )

    def test_nftables_package_actions_are_denied_only_while_a_marker_exists(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            marker = root / "var/lib/remote-coder-relay/maintenance.json"
            marker.parent.mkdir(parents=True)
            environment = os.environ | {"DPKG_ROOT": str(root)}
            for marker_kind in ("absent", "regular", "dangling"):
                with self.subTest(marker=marker_kind):
                    if marker_kind == "regular":
                        marker.write_text("invalid still fences")
                    elif marker_kind == "dangling":
                        marker.unlink()
                        marker.symlink_to("missing")
                    for action in ("stop", "restart", "reload", "try-restart"):
                        result = subprocess.run(
                            ["/bin/sh", str(POLICY), "nftables.service", action],
                            env=environment,
                            check=False,
                        )
                        self.assertEqual(
                            result.returncode, 0 if marker_kind == "absent" else 101
                        )
                    for action in ("start", "status"):
                        result = subprocess.run(
                            ["/bin/sh", str(POLICY), "nftables.service", action],
                            env=environment,
                            check=False,
                        )
                        self.assertEqual(result.returncode, 0)

    def test_relay_actions_are_fenced_without_blocking_other_services(self):
        for service in (
            "haproxy",
            "haproxy.service",
            "tinyproxy.service",
            "ssh",
            "ssh.service",
            "ssh.socket",
            "sshd.service",
            "ssh@42.service",
        ):
            for action in (
                "stop",
                "restart",
                "reload",
                "force-reload",
                "try-restart",
                "reload-or-restart",
                "try-reload-or-restart",
                "(restart)",
            ):
                with self.subTest(service=service, action=action):
                    result = subprocess.run(
                        ["/bin/sh", str(POLICY), service, action], check=False
                    )
                    self.assertEqual(result.returncode, 101)
            for action in ("start", "status"):
                with self.subTest(service=service, action=action):
                    result = subprocess.run(
                        ["/bin/sh", str(POLICY), service, action], check=False
                    )
                    self.assertEqual(result.returncode, 0)
        self.assertEqual(
            subprocess.run(
                ["/bin/sh", str(POLICY), "--quiet", "ssh", "restart"], check=False
            ).returncode,
            101,
        )
        self.assertEqual(
            subprocess.run(
                ["/bin/sh", str(POLICY), "unrelated.service", "restart"], check=False
            ).returncode,
            0,
        )
        self.assertEqual(
            subprocess.run(
                ["/bin/sh", str(POLICY), "unrelated", "(start)"], check=False
            ).returncode,
            101,
        )

    def test_debian_helper_observes_the_policy_before_systemctl(self):
        required = os.environ.get("RC_RELAY_REQUIRE_DEBIAN") == "1"
        if not Path("/usr/bin/deb-systemd-invoke").exists():
            if required:
                self.fail("Debian service helper is required")
            self.skipTest("Debian service helper is unavailable")
        invoke = Path("/usr/sbin/invoke-rc.d")
        if required and (
            not invoke.exists() or not Path("/run/systemd/system").is_dir()
        ):
            self.fail("invoke-rc.d and its systemd query fixture are required")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            policy = root / "usr/sbin/policy-rc.d"
            policy.parent.mkdir(parents=True)
            shutil.copyfile(POLICY, policy)
            policy.chmod(0o755)
            commands = root / "bin"
            commands.mkdir()
            systemctl = commands / "systemctl"
            systemctl.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> "$TEST_CALLS"\ncase "$*" in *is-enabled*) echo enabled ;; esac\n'
            )
            systemctl.chmod(0o755)
            calls = root / "calls"
            environment = os.environ | {
                "DPKG_ROOT": str(root),
                "PATH": f"{commands}:/usr/bin:/bin",
                "TEST_CALLS": str(calls),
            }
            for service, action in (
                ("haproxy.service", "reload"),
                ("tinyproxy.service", "restart"),
                ("ssh.service", "stop"),
            ):
                with self.subTest(service=service, action=action):
                    result = subprocess.run(
                        ["/usr/bin/deb-systemd-invoke", action, service],
                        env=environment,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("returned 101", result.stderr)
                    self.assertFalse(calls.exists())
            marker = root / "var/lib/remote-coder-relay/maintenance.json"
            marker.parent.mkdir(parents=True)
            marker.write_text("preparing")
            result = subprocess.run(
                ["/usr/bin/deb-systemd-invoke", "try-restart", "nftables.service"],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("returned 101", result.stderr)
            self.assertFalse(calls.exists())
            result = subprocess.run(
                ["/usr/bin/deb-systemd-invoke", "start", "haproxy.service"],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("start haproxy.service", calls.read_text())

            if invoke.exists() and Path("/run/systemd/system").is_dir():
                for action in ("stop", "restart", "reload", "force-reload"):
                    with self.subTest(helper="invoke-rc.d", action=action):
                        result = subprocess.run(
                            [str(invoke), "--query", "--quiet", "ssh", action],
                            env=environment,
                            capture_output=True,
                            text=True,
                            check=False,
                        )
                        self.assertEqual(result.returncode, 101, result.stderr)
                result = subprocess.run(
                    [str(invoke), "--query", "--quiet", "ssh", "start"],
                    env=environment,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 104, result.stderr)


class RelayConfigActivationTests(unittest.TestCase):
    def test_rollback_after_uncertain_activation_reactivates_current_configuration(
        self,
    ):
        for failure in ("interrupted", "stopped", "damaged"):
            with (
                self.subTest(failure=failure),
                tempfile.TemporaryDirectory() as temporary,
            ):
                root = Path(temporary)
                incoming, installed = root / "incoming", root / "installed"
                runtime, running, calls = (
                    root / "runtime",
                    root / "running",
                    root / "calls",
                )
                for path in (incoming, installed, runtime):
                    path.write_text("A")
                running.touch()
                incoming.write_text("B")
                shell = r"""
set -eu
activation_dir=$2
source "$1"
systemctl() {
    printf '%s\n' "$*" >> "$CALLS"
    case "$FAILURE" in
        interrupted) cp "$INSTALLED" "$RUNTIME"; kill -TERM $$ ;;
        stopped) rm -f "$RUNNING"; return 1 ;;
        *) cp "$INSTALLED" "$RUNTIME"; : > "$RUNNING" ;;
    esac
}
record_config_change "$INCOMING" "$INSTALLED" haproxy
cp "$INCOMING" "$INSTALLED"
activate_config_change haproxy restart
"""
                pending = root / "pending"
                pending.mkdir()
                command = [
                    "/bin/bash",
                    "-c",
                    shell,
                    "--",
                    str(ACTIVATION),
                    str(pending),
                ]
                environment = os.environ | {
                    "INCOMING": str(incoming),
                    "INSTALLED": str(installed),
                    "RUNTIME": str(runtime),
                    "RUNNING": str(running),
                    "CALLS": str(calls),
                    "FAILURE": "interrupted" if failure == "damaged" else failure,
                }
                result = subprocess.run(
                    command,
                    env=environment,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(result.returncode, 0)
                if failure == "damaged":
                    for record in (pending / "haproxy").iterdir():
                        if record.name != "attempted":
                            record.write_text("")
                incoming.write_text("A")
                result = subprocess.run(
                    command,
                    env=environment | {"FAILURE": "none"},
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(running.exists())
                self.assertEqual(runtime.read_text(), "A")
                self.assertEqual(
                    calls.read_text().splitlines(),
                    ["restart haproxy", "restart haproxy"],
                )
                self.assertFalse((pending / "haproxy").exists())

    def test_only_changed_configuration_triggers_activation_and_failed_action_is_retried(
        self,
    ):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            incoming, installed, calls = (
                root / "incoming",
                root / "installed",
                root / "calls",
            )
            incoming.write_text("old")
            installed.write_text("old")
            shell = r"""
set -eu
activation_dir=$2
calls=$5
mkdir -p "$activation_dir"
source "$1"
systemctl() { printf '%s\n' "$*" >> "$calls"; return "${FAIL_ACTION:-0}"; }
record_config_change "$3" "$4" haproxy
cp "$3" "$4"
activate_config_change haproxy restart
"""
            command = [
                "/bin/bash",
                "-c",
                shell,
                "--",
                str(ACTIVATION),
                str(root / "pending"),
                str(incoming),
                str(installed),
                str(calls),
            ]
            result = subprocess.run(
                command, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(calls.exists())

            incoming.write_text("new")
            result = subprocess.run(
                command,
                env=os.environ | {"FAIL_ACTION": "1"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue((root / "pending/haproxy").exists())
            installed.write_text("new")
            result = subprocess.run(
                command, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                calls.read_text().splitlines(), ["restart haproxy", "restart haproxy"]
            )
            self.assertFalse((root / "pending/haproxy").exists())

    def test_canceled_change_does_not_restart_an_unchanged_service(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            incoming, installed, calls = (
                root / "incoming",
                root / "installed",
                root / "calls",
            )
            incoming.write_text("new")
            installed.write_text("old")
            shell = r"""
set -eu
activation_dir=$2
calls=$5
mkdir -p "$activation_dir"
source "$1"
systemctl() { printf '%s\n' "$*" >> "$calls"; }
record_config_change "$3" "$4" haproxy
activate_config_change haproxy restart
"""
            command = [
                "/bin/bash",
                "-c",
                shell,
                "--",
                str(ACTIVATION),
                str(root / "pending"),
                str(incoming),
                str(installed),
                str(calls),
            ]
            result = subprocess.run(
                command, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(calls.exists())
            self.assertFalse((root / "pending/haproxy").exists())

    def test_removing_a_managed_config_marks_its_service(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            old = root / "old.conf"
            shell = 'set -eu; activation_dir=$2; source "$1"; record_config_removal "$3" ssh'
            command = [
                "/bin/bash",
                "-c",
                shell,
                "--",
                str(ACTIVATION),
                str(root),
                str(old),
            ]
            subprocess.run(command, check=True)
            self.assertFalse((root / "ssh").exists())
            old.write_text("old")
            subprocess.run(command, check=True)
            self.assertTrue((root / "ssh").exists())


if __name__ == "__main__":
    unittest.main()
