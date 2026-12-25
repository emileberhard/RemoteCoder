import fcntl
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import suppress
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import build_support as build
from build_support import Timings, atomic_json
from hang_guard import HANG_SECONDS


def process_state(pid):
    return subprocess.run(
        ["ps", "-p", str(pid), "-o", "stat="], capture_output=True, text=True, check=False
    ).stdout.strip()[:1]


def kill_owned_group(root):
    recorded = root / "leader.pid"
    if not recorded.exists():
        return
    group = int(recorded.read_text())
    rows = subprocess.check_output(["ps", "-axo", "pgid=,args="], text=True)
    if any(
        int(parts[0]) == group and str(root) in parts[1]
        for row in rows.splitlines()
        if len(parts := row.split(None, 1)) == 2
    ):
        with suppress(ProcessLookupError):
            os.killpg(group, signal.SIGKILL)


class BuildAdmissionTests(unittest.TestCase):
    def test_cancellation_reaps_a_group_that_exits_before_signal_delivery(self):
        exited = SimpleNamespace(si_code=os.CLD_KILLED, si_status=signal.SIGTERM)
        for last_signal in (signal.SIGTERM, signal.SIGKILL):
            with self.subTest(last_signal=last_signal):
                child = SimpleNamespace(pid=43210, wait=Mock(return_value=0))
                denied = PermissionError(1, "Operation not permitted")
                before_exit = [None] if last_signal == signal.SIGTERM else [None, None]
                delivery = [denied] if last_signal == signal.SIGTERM else [None, denied]
                clock = SimpleNamespace(now=0)

                def advance(_seconds):
                    clock.now += 1

                with (
                    patch.object(build.subprocess, "Popen", return_value=child),
                    patch.object(build.os, "waitid", side_effect=[*before_exit, exited]),
                    patch.object(build.os, "killpg", side_effect=delivery),
                    patch.object(build, "_group_has_live_members", return_value=False),
                    patch.object(build.time, "monotonic", side_effect=lambda: clock.now),
                    patch.object(build.time, "sleep", side_effect=advance),
                    self.assertRaises(SystemExit) as cancellation,
                ):
                    build.run_owned(
                        ["fixture"], Path.cwd(), {}, None,
                        cancellation=SimpleNamespace(is_set=lambda: True),
                        termination_grace_seconds=0.2,
                    )
                self.assertEqual(cancellation.exception.code, 128 + signal.SIGHUP)
                child.wait.assert_called_once_with()

    def test_signal_permission_failure_for_a_live_group_is_not_hidden(self):
        child = SimpleNamespace(pid=43210, wait=Mock(return_value=0))
        denied = PermissionError(1, "Operation not permitted")
        with (
            patch.object(build.subprocess, "Popen", return_value=child),
            patch.object(build.os, "waitid", return_value=None),
            patch.object(build.os, "killpg", side_effect=[denied, None]),
            patch.object(build, "_group_has_live_members", side_effect=[True, True, False]),
            patch.object(build.time, "sleep"),
            self.assertRaises(PermissionError) as failure,
        ):
            build.run_owned(
                ["fixture"], Path.cwd(), {}, None,
                cancellation=SimpleNamespace(is_set=lambda: True),
            )
        self.assertIs(failure.exception, denied)
        child.wait.assert_called_once_with()

    def test_failed_terminal_publication_preserves_the_previous_record(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "receipt.json"
            path.write_text('{"exitCode": 0}')
            with (
                patch(
                    "build_support.json.dump", side_effect=ValueError("invalid data")
                ),
                self.assertRaises(ValueError),
            ):
                atomic_json(path, {"exitCode": 1})
            self.assertEqual(json.loads(path.read_text()), {"exitCode": 0})
            self.assertEqual(
                [entry.name for entry in path.parent.iterdir()], ["receipt.json"]
            )

    def test_cancellation_keeps_ownership_until_descendant_dies_after_leader_exit(self):
        for inherited_lease in (False, True):
            with (
                self.subTest(inherited_lease=inherited_lease),
                tempfile.TemporaryDirectory() as temporary,
            ):
                root = Path(temporary)
                descendant = """import os,signal,sys
from pathlib import Path
root = Path(sys.argv[1])
signal.signal(signal.SIGTERM, signal.SIG_IGN)
pending = root / 'descendant.tmp'
pending.write_text(str(os.getpid()))
pending.replace(root / 'descendant.pid')
while True:
    signal.pause()
"""
                leader = """import os,signal,subprocess,sys
from pathlib import Path
root = Path(sys.argv[1])
signal.signal(signal.SIGTERM, lambda *_: (root.joinpath('leader-exited').touch(), sys.exit(0)))
pending = root / 'leader.tmp'
pending.write_text(str(os.getpid()))
pending.replace(root / 'leader.pid')
if not sys.stdin.buffer.read(1):
    sys.exit(0)
subprocess.Popen([sys.executable, '-c', sys.argv[2], str(root)], pass_fds=(int(os.environ['OWNED_TEST_FD']),) if sys.argv[3] == 'True' else ())
while True:
    signal.pause()
"""
                bootstrap = """import os,sys,time,types
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import build_support as b
root = Path(sys.argv[2])
observed_exit = 0
def step(_seconds):
    global observed_exit
    root.joinpath('owner-ready').touch()
    leader = root / 'leader.pid'
    if leader.exists() and os.waitid(os.P_PID, int(leader.read_text()), os.WEXITED | os.WNOHANG | os.WNOWAIT) is not None:
        observed_exit += 1
        if observed_exit >= 2:
            root.joinpath('owner-after-leader').touch()
    time.sleep(0.01)
b.time = types.SimpleNamespace(monotonic=lambda: 2 if root.joinpath('allow-escalation').exists() else 0, sleep=step)
with b.file_lease(root / 'source.lock') as fd:
    env = os.environ | {'OWNED_TEST_FD': str(fd)}
    sys.exit(b.run_owned([sys.executable, '-c', sys.argv[3], str(root), sys.argv[4], sys.argv[5]], root, env, sys.stdout, (fd,), termination_grace_seconds=1))
"""
                owner = subprocess.Popen(
                    [
                        sys.executable,
                        "-c",
                        bootstrap,
                        str(SCRIPTS),
                        str(root),
                        leader,
                        descendant,
                        str(inherited_lease),
                    ],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )

                def wait_for_event(owner, path):
                    deadline = time.monotonic() + 60
                    while not path.exists():
                        self.assertIsNone(
                            owner.poll(), f"Owner exited before {path.name}"
                        )
                        self.assertLess(time.monotonic(), deadline, path.name)
                        time.sleep(0.01)

                try:
                    wait_for_event(owner, root / "owner-ready")
                    wait_for_event(owner, root / "leader.pid")
                    group = int((root / "leader.pid").read_text())
                    owner.stdin.write(b".")
                    owner.stdin.flush()
                    wait_for_event(owner, root / "descendant.pid")
                    pid = int((root / "descendant.pid").read_text())
                    with (
                        (root / "source.lock").open("a") as lease,
                        self.assertRaises(BlockingIOError),
                    ):
                        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    owner.send_signal(signal.SIGTERM)
                    wait_for_event(owner, root / "owner-after-leader")
                    self.assertIsNone(owner.poll())
                    self.assertEqual(process_state(group), "Z")
                    self.assertNotIn(process_state(pid), ("", "Z"))
                    with (
                        (root / "source.lock").open("a") as lease,
                        self.assertRaises(BlockingIOError),
                    ):
                        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    (root / "allow-escalation").touch()
                    owner.stdin.close()
                    owner.stdin = None
                    output, errors = owner.communicate(timeout=60)
                    self.assertEqual(
                        owner.returncode, 128 + signal.SIGTERM, output + errors
                    )
                    self.assertIn(process_state(pid), ("", "Z"))
                    with (root / "source.lock").open("a") as lease:
                        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                finally:
                    if owner.stdin is not None:
                        owner.stdin.close()
                        owner.stdin = None
                    if owner.poll() is None:
                        owner.terminate()
                    kill_owned_group(root)
                    try:
                        owner.communicate(timeout=60)
                    except subprocess.TimeoutExpired:
                        owner.kill()
                        kill_owned_group(root)
                        owner.communicate(timeout=60)

    def test_normal_failed_leader_exit_drains_a_term_ignoring_lease_holder(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            child = """import os,signal,sys
from pathlib import Path
root = Path(sys.argv[1])
signal.signal(signal.SIGTERM, signal.SIG_IGN)
p = root / 'descendant.tmp'; p.write_text(str(os.getpid())); p.replace(root / 'descendant.pid')
while True: signal.pause()
"""
            leader = """import os,subprocess,sys,time
from pathlib import Path
root = Path(sys.argv[1])
p = root / 'leader.tmp'; p.write_text(str(os.getpid())); p.replace(root / 'leader.pid')
subprocess.Popen([sys.executable, '-c', sys.argv[2], str(root)], pass_fds=(int(os.environ['OWNED_TEST_FD']),))
while not root.joinpath('descendant.pid').exists(): time.sleep(0.01)
sys.exit(7)
"""
            bootstrap = """import os,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import build_support as b
root = Path(sys.argv[2])
with b.file_lease(root / 'source.lock') as fd:
    result=b.run_owned([sys.executable,'-c',sys.argv[3],str(root),sys.argv[4]],root,os.environ|{'OWNED_TEST_FD':str(fd)},sys.stdout,(fd,),termination_grace_seconds=0.2)
sys.exit(result)
"""
            owner = subprocess.Popen(
                [
                    sys.executable,
                    "-c",
                    bootstrap,
                    str(SCRIPTS),
                    str(root),
                    leader,
                    child,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                self.assertEqual(owner.wait(timeout=60), 7)
                pid = int((root / "descendant.pid").read_text())
                self.assertIn(process_state(pid), ("", "Z"))
                with (root / "source.lock").open("a") as lease:
                    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                kill_owned_group(root)
                if owner.poll() is None:
                    owner.kill()
                owner.communicate(timeout=60)

    def leased_job(self, root: Path, mode: str):
        leader = """import os,subprocess,sys,time
from pathlib import Path
root, mode = Path(sys.argv[1]), sys.argv[2]
root.joinpath('leader.pid').write_text(str(os.getpid()))
descendant = "import os,sys,time; from pathlib import Path; p=Path(sys.argv[1]); t=p.with_suffix('.tmp'); t.write_text(str(os.getpid())); t.replace(p); time.sleep(600)"
subprocess.Popen([sys.executable, '-c', descendant, str(root / 'descendant.pid')], close_fds=False, start_new_session=mode == 'daemon')
while not root.joinpath('descendant.pid').exists(): time.sleep(0.01)
if mode == 'child': time.sleep(600)
"""
        with (root / "owner.err").open("w") as errors:
            return subprocess.Popen(
                [
                    sys.executable,
                    "-c",
                    "import sys; sys.path.insert(0,sys.argv.pop(1)); import build_support as b; "
                    "b.require_build_space = lambda path: None; sys.exit(b.main())",
                    str(SCRIPTS),
                    "--lease",
                    str(root / "build.lock"),
                    "--",
                    sys.executable,
                    "-c",
                    leader,
                    str(root),
                    mode,
                ],
                env=os.environ | {"HOME": str(root)},
                stdout=subprocess.DEVNULL,
                stderr=errors,
            )

    def assert_lease_available(self, path: Path, available: bool):
        with path.open("a") as lease:
            if available:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            else:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_a_daemon_that_leaves_the_job_does_not_keep_its_leases(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            owner = self.leased_job(root, "daemon")
            try:
                self.assertEqual(
                    owner.wait(timeout=60), 0, (root / "owner.err").read_text()
                )
                daemon = int((root / "descendant.pid").read_text())
                os.kill(daemon, 0)
                self.assert_lease_available(root / "build.lock", True)
                self.assert_lease_available(
                    root / "Library/Caches/RemoteCoder-Build/capacity/0.lock", True
                )
            finally:
                if owner.poll() is None:
                    owner.kill()
                if (root / "descendant.pid").exists():
                    try:
                        os.kill(int((root / "descendant.pid").read_text()), signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_a_killed_owner_leaves_its_lease_with_the_running_job(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            owner = self.leased_job(root, "child")
            try:
                deadline = time.monotonic() + 60
                while not (root / "descendant.pid").exists():
                    self.assertIsNone(owner.poll(), (root / "owner.err").read_text())
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.01)
                owner.kill()
                owner.wait(timeout=60)
                self.assert_lease_available(root / "build.lock", False)
                os.killpg(int((root / "leader.pid").read_text()), signal.SIGKILL)
                deadline = time.monotonic() + HANG_SECONDS
                while True:
                    try:
                        self.assert_lease_available(root / "build.lock", True)
                        break
                    except BlockingIOError:
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(0.05)
            finally:
                if owner.poll() is None:
                    owner.kill()
                kill_owned_group(root)

    def test_waiting_worktree_does_not_reserve_an_interactive_slot(self):
        class Blocked(Exception):
            pass

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            lock = root / "source.lock"
            with (
                patch.object(Path, "home", return_value=root),
                build.file_lease(lock),
                patch.object(sys, "argv", ["build_support.py", "--lease", str(lock), "--", "true"]),
                patch.object(build.time, "sleep", side_effect=Blocked),
                patch.object(build, "build_capacity") as capacity,
                self.assertRaises(Blocked),
            ):
                build.main()
            capacity.assert_not_called()

    def test_background_work_leaves_interactive_capacity_available(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            slots = root / "Library/Caches/RemoteCoder-Build/capacity"
            with patch.object(Path, "home", return_value=root), build.build_capacity(True):
                self.assert_lease_available(slots / "0.lock", True)
                self.assert_lease_available(slots / "1.lock", False)

    def test_phase_state_is_readable_while_waiting_and_after_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            run = Path(temporary)
            timings = Timings(run)
            with self.assertRaises(ValueError), timings.phase("capacityWait"):
                self.assertEqual(
                    json.loads((run / "progress.json").read_text())["phase"],
                    "capacityWait",
                )
                raise ValueError("cancelled")
            final = json.loads((run / "progress.json").read_text())
            self.assertIsNone(final["phase"])
            self.assertIn("capacityWait", final["phasesSeconds"])
