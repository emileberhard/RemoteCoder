import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from relay_lab import SERVER
from script_loader import load_script

sys.path.insert(0, str(SERVER))
recover = load_script(SERVER / "maintenance-recover")


class RelayBootRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.clock = 0.0
        self.marker = Path(self.enterContext(tempfile.TemporaryDirectory())) / "maintenance.json"
        self.marker.touch()

        def sleep(seconds):
            self.clock += seconds

        for patcher in (
            patch.object(recover, "MARKER", self.marker),
            patch.object(recover.time, "monotonic", side_effect=lambda: self.clock),
            patch.object(recover.time, "sleep", side_effect=sleep),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            self.enterContext(patcher)
        self.errors = self.enterContext(contextlib.redirect_stderr(io.StringIO()))

    def recover(self, timeout, reconcile):
        with patch.object(recover, "RelayTransaction") as transaction:
            transaction.return_value.__enter__.return_value.reconcile_pending = reconcile
            recover.recover_pending(timeout)

    def test_marker_removed_by_active_owner_ends_retry(self):
        def reconcile(_timeout):
            self.marker.unlink()
            raise RuntimeError("owner holds lock")

        self.recover(180, reconcile)
        self.assertEqual(self.clock, 10)

    def test_retries_unready_services_then_reopens_under_the_owner(self):
        attempts = []

        def reconcile(timeout):
            attempts.append((self.clock, timeout))
            if len(attempts) < 3:
                raise RuntimeError("tunnel unavailable")

        self.recover(25, reconcile)
        self.assertEqual(attempts, [(0, 10), (10, 10), (20, 5)])
        self.assertEqual(self.errors.getvalue().count("tunnel unavailable; retrying"), 2)

    def test_timeout_keeps_marker_and_reports_the_last_failure(self):
        def reconcile(_timeout):
            raise RuntimeError("missing firewall fence")

        with self.assertRaisesRegex(RuntimeError, "missing firewall fence"):
            self.recover(2, reconcile)
        self.assertTrue(self.marker.exists())


if __name__ == "__main__":
    unittest.main()
