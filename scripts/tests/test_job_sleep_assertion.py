import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from process_group import terminate_group
from hang_guard import HANG_SECONDS

CHILD = """import json,os,select,sys
from pathlib import Path
sys.path.insert(0, sys.argv[2])
from process_group import own_identity
root = Path(sys.argv[1])
release = os.open(root / 'release', os.O_RDWR | os.O_NONBLOCK)
p = root / 'child.tmp'; p.write_text(json.dumps(own_identity())); p.replace(root / 'child.json')
while True:
    ready, _, _ = select.select([release, sys.stdin], [], [])
    if release in ready or sys.stdin in ready and not os.read(sys.stdin.fileno(), 1):
        break
"""
OWNER = """import json,sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import build_support as b
root = Path(sys.argv[2])
command = [sys.executable, '-c', sys.argv[3], str(root), sys.argv[1]]
try:
    status = b.run_owned(command, root, __import__('os').environ, sys.stdout, termination_grace_seconds=0.2) if sys.argv[4] == 'owned' else b.run_connected(command).returncode
except SystemExit as error:
    status = error.code
p = root / 'returned.tmp'; p.write_text(json.dumps({'status': status})); p.replace(root / 'returned.json')
sys.stdin.read(1)
"""

HOST_OWNER = r"""import json,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
from job_power import host_job_assertion
root=Path(sys.argv[2])
try:
    with host_job_assertion(['bash','-c'],root/'job.lock') as pid:
        p=root/'host.tmp'; p.write_text(json.dumps({'pid':pid})); p.replace(root/'host.json')
        sys.stdin.read(1)
except SystemExit: pass
p=root/'returned.tmp'; p.write_text('{}'); p.replace(root/'returned.json')
sys.stdin.read(1)
"""
DELETED_SOURCE_OWNER = r"""import shutil,sys
from pathlib import Path
root=Path(sys.argv[2])
copy=root/'scripts'; copy.mkdir()
shutil.copy(Path(sys.argv[1])/'job_power.py',copy)
sys.path.insert(0,str(copy))
from job_power import host_job_assertion
shutil.rmtree(copy)
with host_job_assertion(['bash','-c'],root/'job.lock') as pid:
    print(pid,flush=True)
"""
HOLDER = r"""import fcntl,sys
from pathlib import Path
root=Path(sys.argv[1])
with (root/'job.lock').open('a') as lease:
    fcntl.flock(lease,fcntl.LOCK_EX)
    print('ready',flush=True)
    sys.stdin.read(1)
"""


@unittest.skipUnless(sys.platform == "darwin", "IOPM assertions are a macOS contract")
class JobSleepAssertionTests(unittest.TestCase):
    def held_by(self, pid):
        output = subprocess.check_output(
            ["pmset", "-g", "assertions"], text=True, errors="replace", timeout=HANG_SECONDS
        )
        return any(
            re.search(rf"\bpid {pid}\(", line)
            and 'PreventUserIdleSystemSleep named: "RemoteCoder owned job"' in line
            for line in output.splitlines()
        )

    def wait_for_record(self, owner, path):
        deadline = time.monotonic() + HANG_SECONDS
        while not path.exists():
            if owner.poll() is not None:
                self.fail(
                    f"Owner exited {owner.returncode} before {path.name}: "
                    + owner.stderr.read().decode(errors="replace")
                )
            self.assertLess(time.monotonic(), deadline, path.name)
            time.sleep(0.01)
        return json.loads(path.read_text())

    def wait_for_release(self, pid):
        deadline = time.monotonic() + HANG_SECONDS
        while self.held_by(pid):
            self.assertLess(
                time.monotonic(),
                deadline,
                "Owner retained its completed job sleep assertion",
            )
            time.sleep(0.02)

    def test_host_assertion_starts_after_its_source_is_deleted(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                [sys.executable, "-c", DELETED_SOURCE_OWNER, str(SCRIPTS), directory],
                capture_output=True,
                text=True,
                timeout=HANG_SECONDS,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(result.stdout.strip().isdigit())

    def test_connected_host_assertion_drains_a_live_writer_after_client_death(self):
        for ending in ("normal", "owner-killed"):
            with (
                self.subTest(ending=ending),
                tempfile.TemporaryDirectory() as temporary,
            ):
                root = Path(temporary)
                with subprocess.Popen(
                    [sys.executable, "-c", HOST_OWNER, str(SCRIPTS), str(root)],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    start_new_session=True,
                ) as owner:
                    pid = None
                    try:
                        pid = self.wait_for_record(owner, root / "host.json")["pid"]
                        self.assertTrue(self.held_by(pid))
                        with subprocess.Popen(
                            [sys.executable, "-c", HOLDER, str(root)],
                            stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE,
                        ) as holder:
                            self.assertEqual(holder.stdout.readline(), b"ready\n")
                            if ending == "owner-killed":
                                owner.kill()
                                owner.wait(timeout=HANG_SECONDS)
                            else:
                                owner.stdin.write(b".")
                                owner.stdin.flush()
                            self.assertTrue(
                                self.held_by(pid),
                                "Client loss released power protection before the writer drained",
                            )
                            holder.stdin.write(b".")
                            holder.stdin.flush()
                            holder.communicate(timeout=HANG_SECONDS)
                        self.wait_for_release(pid)
                        if ending != "owner-killed":
                            self.wait_for_record(owner, root / "returned.json")
                    finally:
                        if owner.poll() is None:
                            owner.stdin.close()
                            owner.stdin = None
                        try:
                            owner.communicate(timeout=HANG_SECONDS)
                        except subprocess.TimeoutExpired:
                            owner.kill()
                            owner.communicate(timeout=HANG_SECONDS)
                        if pid is not None:
                            self.wait_for_release(pid)

    def test_owned_runner_assertion_covers_dispatch_and_releases_before_owner_exit(
        self,
    ):
        for runner, ending in (("owned", "normal"), ("owned", "cancelled"), ("connected", "normal")):
            with (
                self.subTest(runner=runner, ending=ending),
                tempfile.TemporaryDirectory() as temporary,
            ):
                root = Path(temporary)
                os.mkfifo(root / "release", 0o600)
                with subprocess.Popen(
                    [sys.executable, "-c", OWNER, str(SCRIPTS), str(root), CHILD, runner],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    start_new_session=True,
                ) as owner:
                    child = None
                    release = None
                    try:
                        child = self.wait_for_record(owner, root / "child.json")
                        self.assertTrue(
                            self.held_by(owner.pid),
                            "Dispatched job has no idle-system-sleep assertion",
                        )
                        if ending == "cancelled":
                            owner.send_signal(signal.SIGTERM)
                        else:
                            release = os.open(root / "release", os.O_WRONLY | os.O_NONBLOCK)
                            os.write(release, b".")
                        result = self.wait_for_record(owner, root / "returned.json")
                        self.assertEqual(
                            result["status"], 128 + signal.SIGTERM if ending == "cancelled" else 0
                        )
                        self.assertIsNone(owner.poll())
                        self.wait_for_release(owner.pid)
                    finally:
                        if release is not None:
                            os.close(release)
                        if child is not None:
                            terminate_group(child, 0.2)
                        if owner.poll() is None:
                            owner.stdin.write(b".")
                            owner.stdin.flush()
                        try:
                            owner.communicate(timeout=HANG_SECONDS)
                        except subprocess.TimeoutExpired:
                            owner.kill()
                            owner.communicate(timeout=HANG_SECONDS)


if __name__ == "__main__":
    unittest.main()
