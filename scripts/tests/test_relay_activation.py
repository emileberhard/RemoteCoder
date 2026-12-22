import argparse
import configparser
import contextlib
import importlib.util
import io
import os
import re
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


def load_relay():
    maintainer = types.ModuleType("maintainer_config")
    maintainer.load = dict
    maintainer.path = lambda: Path("/unused/maintainer.json")
    spec = importlib.util.spec_from_file_location("relay_fixture", ROOT / "scripts/relay.py")
    relay = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {"maintainer_config": maintainer}):
        spec.loader.exec_module(relay)
    return relay


class RelayProvisioningTests(unittest.TestCase):
    def test_nftables_restarts_leave_haproxy_and_the_firewall_running(self):
        unit = configparser.ConfigParser(interpolation=None)
        unit.read(ROOT / "relay/server/haproxy-maintenance.conf")
        self.assertIn("nftables.service", unit["Unit"]["Wants"].split())
        self.assertIn("nftables.service", unit["Unit"]["After"].split())
        for directive in ("Requires", "BindsTo", "PartOf", "StopPropagatedFrom"):
            self.assertNotIn(
                "nftables.service", unit["Unit"].get(directive, "").split()
            )
        lines = (
            (ROOT / "relay/server/nftables-maintenance.conf").read_text().splitlines()
        )
        self.assertEqual(
            [line for line in lines if line.startswith("ExecStop=")],
            ["ExecStop=", "ExecStop=/usr/bin/true"],
        )

    def test_host_identity_survives_a_bonjour_rename(self):
        relay = load_relay()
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

    def test_provisioning_sends_every_installed_file_and_staging_sends_no_secrets(self):
        relay = load_relay()
        layout = {
            "server": {
                "provisioner": "fixture",
                "address": "192.0.2.1",
                "certificateName": "relay.test",
            },
            "hosts": {"fixture": {"port": 20001, "target": "fixture.relay.test"}},
        }

        def sent(command):
            with (
                patch.object(relay, "topology", return_value=layout),
                patch.object(relay, "this_host", return_value="fixture"),
                patch.object(relay, "admin_ssh", return_value=b"") as transport,
                contextlib.redirect_stdout(io.StringIO()),
            ):
                command(argparse.Namespace())
            with tarfile.open(
                fileobj=io.BytesIO(transport.call_args.kwargs["input"])
            ) as archive:
                return set(archive.getnames())

        with (
            patch.object(
                relay,
                "server_secrets",
                return_value=(b"key", b"certificate", "credential"),
            ),
            patch.object(relay, "tracked_tunnel_keys", return_value={}),
            patch.object(relay, "spki_sha256", return_value="pin"),
        ):
            provisioned = sent(relay.provision)
        script = (ROOT / "relay/server/apply.sh").read_text()
        self.assertLessEqual(set(re.findall(r"\$src/([\w.-]+)", script)), provisioned)

        with patch.object(
            relay, "server_secrets", side_effect=AssertionError("stage reads secrets")
        ):
            staged = sent(relay.stage)
        self.assertIn("stage.sh", staged)
        self.assertFalse(staged & {"credential", "relay.pem"})


class RelayPolicyTests(unittest.TestCase):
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
        relay = ("haproxy", "haproxy.service", "tinyproxy.service", "ssh", "ssh.service", "ssh.socket", "sshd.service", "ssh@42.service")
        actions = ("stop", "reload", "force-reload", "try-restart", "reload-or-restart", "try-reload-or-restart", "(restart)")
        environment = os.environ.copy()
        environment.pop("REMOTE_CODER_RELAY_STAGE_PACKAGES", None)
        staging = environment | {"REMOTE_CODER_RELAY_STAGE_PACKAGES": "1"}
        for variables, arguments, expected in (
            *((environment, (service, "restart"), 101) for service in relay),
            *((environment, ("ssh", action), 101) for action in actions),
            (environment, ("--quiet", "ssh", "restart"), 101),
            (environment, ("unrelated", "(start)"), 101),
            (environment, ("ssh", "start"), 0),
            (environment, ("ssh", "status"), 0),
            (environment, ("unrelated.service", "restart"), 0),
            (environment, ("cron.service", "start"), 0),
            (staging, ("cron.service", "start"), 101),
        ):
            with self.subTest(arguments=arguments, staging=variables is staging):
                result = subprocess.run(["/bin/sh", str(POLICY), *arguments], env=variables, check=False)
                self.assertEqual(result.returncode, expected)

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
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.pending = self.root / "pending"

    def activate(self, body, **variables):
        self.pending.mkdir(exist_ok=True)
        return subprocess.run(
            ["/bin/bash", "-c", 'set -eu; activation_dir=$2; source "$1"; cd "$3"\n' + body, "--",
             str(ACTIVATION), str(self.pending), str(self.root)],
            env=os.environ | variables, capture_output=True, text=True, check=False,
        )

    def test_rollback_after_uncertain_activation_reactivates_current_configuration(
        self,
    ):
        install = r"""
systemctl() {
    printf '%s\n' "$*" >> calls
    case "$FAILURE" in
        interrupted) cp installed runtime; kill -TERM $$ ;;
        stopped) rm -f running; return 1 ;;
        *) cp installed runtime; : > running ;;
    esac
}
record_config_change incoming installed haproxy
cp incoming installed
activate_config_change haproxy restart
"""
        for failure in ("interrupted", "stopped", "damaged"):
            with self.subTest(failure=failure):
                for name in ("installed", "runtime"):
                    (self.root / name).write_text("A")
                (self.root / "running").touch()
                (self.root / "calls").unlink(missing_ok=True)
                (self.root / "incoming").write_text("B")
                result = self.activate(install, FAILURE="interrupted" if failure == "damaged" else failure)
                self.assertNotEqual(result.returncode, 0)
                if failure == "damaged":
                    for record in (self.pending / "haproxy").iterdir():
                        if record.name != "attempted":
                            record.write_text("")
                (self.root / "incoming").write_text("A")
                result = self.activate(install, FAILURE="none")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue((self.root / "running").exists())
                self.assertEqual((self.root / "runtime").read_text(), "A")
                self.assertEqual(
                    (self.root / "calls").read_text().splitlines(),
                    ["restart haproxy", "restart haproxy"],
                )
                self.assertFalse((self.pending / "haproxy").exists())

    def test_canceled_change_does_not_restart_an_unchanged_service(self):
        (self.root / "incoming").write_text("new")
        (self.root / "installed").write_text("old")
        result = self.activate("""
systemctl() { touch calls; }
record_config_change incoming installed haproxy
test -d "$activation_dir/haproxy"
activate_config_change haproxy restart
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "calls").exists())
        self.assertFalse((self.pending / "haproxy").exists())

    def test_removing_a_managed_config_marks_its_service(self):
        for present in (False, True):
            if present:
                (self.root / "old.conf").write_text("old")
            result = self.activate("record_config_removal old.conf ssh")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((self.pending / "ssh").exists(), present)


if __name__ == "__main__":
    unittest.main()
