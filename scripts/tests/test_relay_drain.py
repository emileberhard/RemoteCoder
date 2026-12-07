import importlib
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch
from zoneinfo import ZoneInfo

SERVER = Path(__file__).resolve().parents[2] / "relay/server"
sys.path.insert(0, str(SERVER))
drain = importlib.import_module("maintenance_drain")
state = importlib.import_module("maintenance_state")


class RelayDrainTests(unittest.TestCase):
    def test_candidate_and_fenced_checks_require_opposite_admission_states(self):
        with (
            patch.object(drain, "tracking_is_configured"),
            patch.object(
                drain, "fence_is_absent", side_effect=RuntimeError("already fenced")
            ),
            patch.object(drain, "fence_is_configured"),
            patch.object(drain, "_live_work", return_value=False),
        ):
            with self.assertRaisesRegex(RuntimeError, "already fenced"):
                drain.candidate_snapshot({}, 10)
            self.assertFalse(drain.snapshot({}, 10))
        with (
            patch.object(drain, "tracking_is_configured"),
            patch.object(drain, "fence_is_absent"),
            patch.object(
                drain, "fence_is_configured", side_effect=RuntimeError("fence missing")
            ),
            patch.object(drain, "_live_work", return_value=False),
        ):
            self.assertFalse(drain.candidate_snapshot({}, 10))
            with self.assertRaisesRegex(RuntimeError, "fence missing"):
                drain.snapshot({}, 10)

    def test_reboot_window_uses_stockholm_time_in_winter_and_summer(self):
        stockholm = ZoneInfo("Europe/Stockholm")
        with patch.object(state, "datetime") as clock:
            for month in (1, 7):
                for minute, expected in ((32, False), (33, True), (34, False)):
                    clock.now.return_value = datetime(
                        2026, month, 14, 6, minute, tzinfo=stockholm
                    )
                    self.assertEqual(state._reboot_window(), expected)
                    clock.now.assert_called_with(stockholm)

    def test_local_boot_health_requires_services_fence_and_all_listeners(self):
        units = []
        identity = {"worker": {"pid": 7}}

        def command(args, _deadline):
            units.append(args[-1])
            if args[-1] == "ssh.service" and len(units) > 4:
                raise RuntimeError("SSH is not active")
            return ""

        with (
            patch.object(drain, "command", side_effect=command),
            patch.object(drain, "tracking_is_configured") as tracking,
            patch.object(drain, "fence_is_configured") as fence,
            patch.object(drain, "tracked_ports", return_value={443, 8888, 20001}),
            patch.object(drain, "haproxy_identity", return_value=identity),
            patch.object(drain, "listener_queues", return_value=False) as listeners,
            patch.object(drain, "haproxy_busy", return_value=False),
        ):
            self.assertEqual(drain.verify_local_boot_prerequisites(10), identity)
            self.assertEqual(
                units,
                [
                    "nftables.service",
                    "ssh.service",
                    "tinyproxy.service",
                    "haproxy.service",
                ],
            )
            tracking.assert_called_once()
            fence.assert_called_once()
            listeners.assert_called_once_with({443, 8888, 20001})
            with self.assertRaises(RuntimeError):
                drain.verify_local_boot_prerequisites(10)

    def test_candidate_waits_with_admission_open_until_idle(self):
        clock = [0.0]
        checks = []

        def snapshot(identity, deadline):
            checks.append((identity, deadline, clock[0]))
            return len(checks) < 3

        def sleep(seconds):
            clock[0] += seconds

        with (
            patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(drain.time, "sleep", side_effect=sleep),
            patch.object(drain, "candidate_snapshot", side_effect=snapshot),
        ):
            drain.wait_for_candidate({"worker": 7}, 5)
        self.assertEqual(checks, [({"worker": 7}, 5, n) for n in (0, 1, 2)])

    def test_candidate_deadline_does_not_accept_a_late_idle_result(self):
        clock = [0.0]

        def late_snapshot(_identity, _deadline):
            clock[0] = 4
            return False

        with (
            patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(drain, "candidate_snapshot", side_effect=late_snapshot),
            self.assertRaises(TimeoutError),
        ):
            drain.wait_for_candidate({}, 3)

    def test_candidate_timeout_reports_last_busy_signal_and_phase(self):
        clock = [0.0]
        with (
            patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(
                drain.time,
                "sleep",
                side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds),
            ),
            patch.object(
                drain,
                "candidate_snapshot",
                return_value="tracked connections on port 20001",
            ),
            self.assertRaisesRegex(
                TimeoutError,
                "idle candidate timed out; last busy observation: tracked connections on port 20001",
            ),
        ):
            drain.wait_for_candidate({}, 3)

    def test_live_work_identifies_the_first_busy_signal(self):
        identity = {"worker": 7}
        with (
            patch.object(drain, "tracked_ports", return_value={443}),
            patch.object(drain, "haproxy_identity", return_value=identity),
            patch.object(drain, "active_conntrack") as conntrack,
            patch.object(drain, "listener_queues") as queues,
            patch.object(drain, "haproxy_busy") as haproxy,
        ):
            for values, expected in (
                (
                    ((443, "SYN_RECV"), False, False),
                    "tracked connections on port 443 (SYN_RECV; HAProxy idle)",
                ),
                (
                    ((20001, "ESTABLISHED"), False, True),
                    "tracked connections on port 20001 (ESTABLISHED; HAProxy busy)",
                ),
                ((None, 8888, False), "listener queue on port 8888"),
                ((None, False, True), "HAProxy connections or sessions"),
                ((None, False, False), None),
            ):
                conntrack.return_value, queues.return_value, haproxy.return_value = (
                    values
                )
                self.assertEqual(drain._live_work(identity, 10), expected)

    def test_fenced_drain_timeout_reports_last_busy_signal(self):
        clock = [0.0]
        with (
            patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(
                drain.time,
                "sleep",
                side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds),
            ),
            patch.object(drain, "snapshot", return_value="listener queue on port 8888"),
            self.assertRaisesRegex(
                TimeoutError,
                "relay drain timed out; last busy observation: listener queue on port 8888",
            ),
        ):
            drain.wait_for_drain({}, 3)

    def test_timeout_keeps_busy_signal_after_clean_poll(self):
        def check(phase):
            clock = [0.0]
            observations = iter(("tracked connections on port 443", None))

            def sleep(seconds):
                clock[0] += seconds

            def snapshot(_identity, _deadline):
                result = next(observations)
                if phase == "candidate" and result is None:
                    clock[0] = 3
                return result

            with (
                self.subTest(phase=phase),
                patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
                patch.object(drain.time, "sleep", side_effect=sleep),
                patch.object(
                    drain,
                    "candidate_snapshot" if phase == "candidate" else "snapshot",
                    side_effect=snapshot,
                ),
                self.assertRaisesRegex(
                    TimeoutError,
                    "last busy observation: tracked connections on port 443; cause: deadline expired",
                ),
            ):
                (
                    drain.wait_for_candidate
                    if phase == "candidate"
                    else drain.wait_for_drain
                )({}, 3)

        for phase in ("candidate", "drain"):
            check(phase)

    def test_inspection_timeout_reports_phase_last_busy_and_cause(self):
        def check(phase, error):
            clock = [0.0]

            def sleep(seconds):
                clock[0] += seconds

            with (
                self.subTest(phase=phase, error=type(error).__name__),
                patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
                patch.object(drain.time, "sleep", side_effect=sleep),
                patch.object(
                    drain,
                    "candidate_snapshot" if phase == "candidate" else "snapshot",
                    side_effect=["tracked connections on port 443", error],
                ),
                self.assertRaises(TimeoutError) as raised,
            ):
                (
                    drain.wait_for_candidate
                    if phase == "candidate"
                    else drain.wait_for_drain
                )({}, 10)
            message = str(raised.exception)
            self.assertIn(
                "idle candidate timed out"
                if phase == "candidate"
                else "relay drain timed out",
                message,
            )
            self.assertIn(
                "last busy observation: tracked connections on port 443", message
            )
            self.assertIn(str(error), message)

        for phase in ("candidate", "drain"):
            for error in (
                TimeoutError("socket stalled"),
                subprocess.TimeoutExpired("conntrack", 5),
            ):
                check(phase, error)

    def test_haproxy_socket_timeout_names_its_inspection(self):
        clock = [0.0]
        calls = [0]

        def snapshot(_identity, deadline):
            calls[0] += 1
            if calls[0] == 1:
                return "tracked connections on port 443"
            return drain.haproxy_command("show proc", deadline)

        with (
            patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(
                drain.time,
                "sleep",
                side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds),
            ),
            patch.object(drain, "candidate_snapshot", side_effect=snapshot),
            patch.object(drain.socket, "socket") as socket_factory,
            self.assertRaisesRegex(
                TimeoutError,
                "idle candidate timed out; last busy observation: tracked connections on port 443; cause: HAProxy status socket: timed out",
            ),
        ):
            socket_factory.return_value.__enter__.return_value.connect.side_effect = (
                TimeoutError("timed out")
            )
            drain.wait_for_candidate({}, 10)

    def test_two_clean_passes_follow_grace_and_a_busy_pass_resets_progress(self):
        clock = [0.0]
        passes = []

        def sleep(seconds):
            clock[0] += seconds

        def snapshot(identity, deadline):
            self.assertEqual(identity, {"worker": 7})
            self.assertEqual(deadline, 10)
            passes.append(clock[0])
            return len(passes) == 2

        with (
            patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(drain.time, "sleep", side_effect=sleep),
            patch.object(drain, "snapshot", side_effect=snapshot),
        ):
            drain.wait_for_drain({"worker": 7}, 10)
        self.assertEqual(passes, [1, 2, 3, 4])

    def test_busy_or_slow_inspection_cannot_outlive_the_deadline_and_succeed(self):
        def check_timeout(inspection_cost):
            clock = [0.0]

            def sleep(seconds):
                clock[0] += seconds

            def snapshot(_identity, _deadline):
                clock[0] += inspection_cost
                return not inspection_cost

            with (
                patch.object(drain.time, "monotonic", side_effect=lambda: clock[0]),
                patch.object(drain.time, "sleep", side_effect=sleep),
                patch.object(drain, "snapshot", side_effect=snapshot),
                self.assertRaises(TimeoutError),
            ):
                drain.wait_for_drain({}, 3)

        for inspection_cost in (0, 4):
            with self.subTest(inspection_cost=inspection_cost):
                check_timeout(inspection_cost)

    def test_ports_are_read_from_tinyproxy_and_invalid_configuration_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "tinyproxy.conf"
            with patch.object(drain, "TINYPROXY_CONFIG", config):
                config.write_text("ConnectPort 2222\nConnectPort 3333\n")
                self.assertEqual(drain.tracked_ports(), {443, 8888, 2222, 3333})
                for value in ("", "ConnectPort 0\n", "ConnectPort 22 extra\n"):
                    config.write_text(value)
                    with self.assertRaises(RuntimeError):
                        drain.tracked_ports()

    def test_unadmitted_handshakes_do_not_block(self):
        with patch.object(
            drain,
            "command",
            return_value="tcp 6 50 SYN_RECV\ntcp 6 90 SYN_SENT\ntcp 6 10 TIME_WAIT\n",
        ):
            self.assertIsNone(drain.active_conntrack({443}))

    def test_nonterminal_entries_block_in_both_families_and_unknown_state_fails(self):
        calls = []

        def command(args, _deadline):
            calls.append(args)
            if args[3] == "ipv6" and args[-1] == "8888":
                return "tcp 6 90 ESTABLISHED\n"
            return "tcp 6 10 TIME_WAIT\ntcp 6 10 CLOSE\ntcp 6 50 SYN_RECV\n"

        with patch.object(drain, "command", side_effect=command):
            self.assertEqual(drain.active_conntrack({443, 8888}), (8888, "ESTABLISHED"))
        self.assertEqual(len(calls), 4)
        with (
            patch.object(drain, "command", return_value="tcp 6 3 NEW_STATE\n"),
            self.assertRaises(RuntimeError),
        ):
            drain.active_conntrack({443})


if __name__ == "__main__":
    unittest.main()
