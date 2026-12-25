import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from subprocess import CompletedProcess
from unittest.mock import patch

from relay_lab import SERVER, require

sys.path.insert(0, str(SERVER))
import maintenance_updates as updates


class RelayUpdatesTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.proc = root / "proc"
        self.cgroup = root / "cgroup"
        self.flag = root / "reboot-required"
        self.status = root / "status"
        self.status.write_text("installed package state")
        self.log = root / "dpkg.log"
        self.log.write_text("2026-11-15 01:00:00 startup archives unpack\n")
        self.proc.mkdir()
        for unit, pid in zip(updates.SERVICES, (11, 12, 13)):
            group = self.cgroup / "system.slice" / unit
            group.mkdir(parents=True)
            (group / "cgroup.procs").write_text(f"{pid}\n")
            process = self.proc / str(pid)
            process.mkdir()
            (process / "maps").write_text(
                "1000-2000 r-xp 0000 00:00 0 /usr/lib/libcurrent.so\n"
            )
            (process / "exe").symlink_to("/usr/sbin/service")
        self.patches = (
            patch.object(updates, "PROC", self.proc),
            patch.object(updates, "CGROUP", self.cgroup),
            patch.object(updates, "REBOOT_REQUIRED", self.flag),
            patch.object(updates, "DPKG_STATUS", self.status),
            patch.object(updates, "DPKG_LOG", self.log),
            patch.object(updates, "ATTEMPT", root / "update-attempt.json"),
            patch.object(
                updates, "boot_id", return_value="00000000-0000-4000-8000-000000000001"
            ),
            patch.object(updates.subprocess, "run", side_effect=self.systemctl),
        )
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)

    def systemctl(self, command, **_kwargs):
        unit = command[2]
        if unit == "tailscaled.service":
            return CompletedProcess(
                command, 0, "LoadState=not-found\nActiveState=inactive\nControlGroup=\n"
            )
        return CompletedProcess(
            command,
            0,
            f"LoadState=loaded\nActiveState=active\nControlGroup=/system.slice/{unit}\n",
        )

    def test_flag_and_replaced_library_or_executable_request_reboot(self):
        self.assertIsNone(updates.reboot_evidence())
        self.flag.touch()
        self.assertIsNotNone(updates.reboot_evidence())
        self.flag.unlink()
        maps = self.proc / "12" / "maps"
        maps.write_text("1000-2000 r-xp 0000 00:00 0 /usr/lib/libssl.so.3 (deleted)\n")
        self.assertIsNotNone(updates.reboot_evidence())
        maps.write_text(
            "1000-2000 r--p 0000 00:00 0 /usr/lib/locale/archive (deleted)\n"
        )
        self.assertIsNone(updates.reboot_evidence())
        maps.write_text("1000-2000 r-xp 0000 00:00 0 /tmp/not-a-library (deleted)\n")
        self.assertIsNone(updates.reboot_evidence())
        exe = self.proc / "13" / "exe"
        exe.unlink()
        exe.symlink_to("/usr/sbin/sshd (deleted)")
        self.assertIsNotNone(updates.reboot_evidence())

    def test_child_control_group_is_counted(self):
        group = self.cgroup / "system.slice" / "ssh.service" / "child"
        group.mkdir()
        (group / "cgroup.procs").write_text("14\n")
        process = self.proc / "14"
        process.mkdir()
        (process / "maps").write_text(
            "1000-2000 r-xp 0000 00:00 0 /lib/libcrypto.so (deleted)\n"
        )
        (process / "exe").symlink_to("/usr/sbin/service")
        self.assertIsNotNone(updates.reboot_evidence())

    def test_unreadable_or_missing_service_state_aborts(self):
        (self.cgroup / "system.slice" / "haproxy.service" / "cgroup.procs").unlink()
        with self.assertRaisesRegex(RuntimeError, "unreadable control group"):
            updates.reboot_evidence()

    def test_optional_service_load_failure_is_not_reported_as_absent(self):
        result = CompletedProcess(
            [], 0, "LoadState=error\nActiveState=inactive\nControlGroup=\n"
        )
        with (
            patch.object(updates.subprocess, "run", return_value=result),
            self.assertRaisesRegex(RuntimeError, "not active and loaded"),
        ):
            updates.service_processes("tailscaled.service", optional=True)

    def test_real_deleted_library_mapping_and_executable_in_sandbox(self):
        require(self, "bwrap")
        self.patches[-1].stop()
        fixture = Path(self.temporary.name) / "sandbox"
        fixture.mkdir()
        code = r"""
import mmap, os, shutil, subprocess, sys
sys.path.insert(0, '/tmp/source')
import maintenance_updates as updates
path = '/usr/lib/locale/libtest.so'
with open(path, 'wb') as source:
    source.write(b'x' * 4096)
with open(path, 'rb') as source:
    mapping = mmap.mmap(source.fileno(), 0, flags=mmap.MAP_PRIVATE, prot=mmap.PROT_READ | mmap.PROT_EXEC)
    os.unlink(path)
    assert updates.process_replaced_files(os.getpid())
    mapping.close()
shutil.copy('/usr/bin/cat', '/tmp/cat')
process = subprocess.Popen(['/tmp/cat'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
try:
    process.stdin.write(b'x')
    assert process.stdout.read(1) == b'x'
    os.unlink('/tmp/cat')
    assert updates.process_replaced_files(process.pid) == {'/tmp/cat (deleted)'}
finally:
    process.terminate()
    process.wait(timeout=5)
"""
        result = subprocess.run(
            [
                "bwrap",
                "--unshare-all",
                "--die-with-parent",
                "--ro-bind",
                "/",
                "/",
                "--tmpfs",
                "/tmp",
                "--proc",
                "/proc",
                "--dev",
                "/dev",
                "--ro-bind",
                str(SERVER),
                "/tmp/source",
                "--bind",
                str(fixture),
                "/usr/lib/locale",
                "/usr/bin/python3",
                "-c",
                code,
            ],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
