import configparser
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from relay_lab import SERVER, require

HAPROXY = "/usr/sbin/haproxy"
NFT = "/usr/sbin/nft"
UNIT = Path("/lib/systemd/system/haproxy.service")
NFT_UNIT = Path("/lib/systemd/system/nftables.service")


class RelaySystemdTests(unittest.TestCase):
    def test_rendered_haproxy_unit_and_maintenance_dropin_verify(self):
        require(self, "bwrap", "systemd-analyze", HAPROXY, NFT, str(UNIT), str(NFT_UNIT))
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory)
            units = fixture / "units"
            dropin = units / "haproxy.service.d"
            dropin.mkdir(parents=True)
            shutil.copyfile(UNIT, units / "haproxy.service")
            shutil.copyfile(
                SERVER / "haproxy-maintenance.conf", dropin / "maintenance.conf"
            )
            nft_dropin = units / "nftables.service.d"
            nft_dropin.mkdir()
            shutil.copyfile(NFT_UNIT, units / "nftables.service")
            shutil.copyfile(
                SERVER / "nftables-maintenance.conf", nft_dropin / "maintenance.conf"
            )
            for name in (
                "remote-coder-relay-maintenance-recover.service",
                "remote-coder-relay-maintenance-recover.path",
                "remote-coder-relay-hosts.service",
                "remote-coder-relay-maintenance.service",
                "remote-coder-relay-maintenance.timer",
            ):
                shutil.copyfile(SERVER / name, units / name)
            startup = fixture / "maintenance-startup"
            shutil.copyfile(SERVER / "maintenance-startup", startup)
            startup.chmod(0o755)
            recovery = fixture / "maintenance-recover"
            shutil.copyfile(SERVER / "maintenance-recover", recovery)
            recovery.chmod(0o755)
            prepare = fixture / "maintenance-prepare"
            shutil.copyfile(SERVER / "maintenance-prepare", prepare)
            prepare.chmod(0o755)
            hosts = fixture / "remote-coder-relay-hosts"
            shutil.copyfile(SERVER / "remote-coder-relay-hosts", hosts)
            hosts.chmod(0o755)
            command = [
                "bwrap",
                "--unshare-all",
                "--die-with-parent",
                "--ro-bind",
                "/",
                "/",
                "--tmpfs",
                "/tmp",
                "--tmpfs",
                "/run",
                "--tmpfs",
                "/etc",
                "--proc",
                "/proc",
                "--dev",
                "/dev",
                "--ro-bind",
                str(fixture),
                "/tmp/fixture",
                "--tmpfs",
                "/usr/sbin",
                "--ro-bind",
                HAPROXY,
                "/usr/sbin/haproxy",
                "--ro-bind",
                NFT,
                "/usr/sbin/nft",
                "--tmpfs",
                "/usr/local/lib",
                "--dir",
                "/usr/local/lib/remote-coder-relay",
                "--ro-bind",
                str(startup),
                "/usr/local/lib/remote-coder-relay/maintenance-startup",
                "--ro-bind",
                str(recovery),
                "/usr/local/lib/remote-coder-relay/maintenance-recover",
                "--ro-bind",
                str(prepare),
                "/usr/local/lib/remote-coder-relay/maintenance-prepare",
                "--tmpfs",
                "/usr/local/sbin",
                "--ro-bind",
                str(hosts),
                "/usr/local/sbin/remote-coder-relay-hosts",
                "/usr/bin/env",
                "SYSTEMD_UNIT_PATH=/tmp/fixture/units:",
                "systemd-analyze",
                "--man=no",
                "verify",
                "/tmp/fixture/units/haproxy.service",
                "/tmp/fixture/units/nftables.service",
                "/tmp/fixture/units/remote-coder-relay-maintenance-recover.service",
                "/tmp/fixture/units/remote-coder-relay-maintenance-recover.path",
                "/tmp/fixture/units/remote-coder-relay-maintenance.service",
                "/tmp/fixture/units/remote-coder-relay-maintenance.timer",
            ]
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=20, check=False
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            (dropin / "maintenance.conf").write_text(
                "[Service]\nExecStartPre=/nonexistent-relay-check\n"
            )
            invalid = subprocess.run(
                command, capture_output=True, text=True, timeout=20, check=False
            )
            self.assertNotEqual(invalid.returncode, 0, "the drop-in was not verified")
            self.assertIn("nonexistent-relay-check", invalid.stderr)
            shutil.copyfile(
                SERVER / "haproxy-maintenance.conf", dropin / "maintenance.conf"
            )
            (nft_dropin / "maintenance.conf").write_text(
                "[Service]\nExecStop=\nExecStop=/nonexistent-nft-check\n"
            )
            invalid_nft = subprocess.run(
                command, capture_output=True, text=True, timeout=20, check=False
            )
            self.assertNotEqual(
                invalid_nft.returncode, 0, "the nftables drop-in was not verified"
            )
            self.assertIn("nonexistent-nft-check", invalid_nft.stderr)

    def test_calendar_tracks_stockholm_daylight_saving(self):
        require(self, "systemd-analyze")
        timer = configparser.ConfigParser(interpolation=None)
        timer.read(SERVER / "remote-coder-relay-maintenance.timer")
        for month, utc_hour in (("01", "05"), ("07", "04")):
            with self.subTest(month=month):
                result = subprocess.run(
                    [
                        "systemd-analyze",
                        "calendar",
                        f"--base-time=2026-{month}-14 00:00:00 UTC",
                        timer["Timer"]["OnCalendar"],
                    ],
                    env=os.environ | {"LC_ALL": "C"},
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"2026-{month}-14 {utc_hour}:33:00 UTC", result.stdout)


if __name__ == "__main__":
    unittest.main()
