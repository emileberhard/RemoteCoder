import importlib.util
import io
import subprocess
import sys
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
spec = importlib.util.spec_from_file_location("core_test", SCRIPTS / "core-test.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class NativeTestSelectionTests(unittest.TestCase):
    def setUp(self):
        streams = ExitStack()
        self.addCleanup(streams.close)
        streams.enter_context(redirect_stdout(io.StringIO()))
        streams.enter_context(redirect_stderr(io.StringIO()))

    def test_a_typo_or_absent_report_cannot_create_successful_verification(self):
        empty = '<testsuites><testsuite tests="0"/></testsuites>'
        skipped = "<testsuite><testcase><skipped/></testcase></testsuite>"
        executed = '<testsuite><testcase name="actual"/></testsuite>'
        for reports in (
            (None, None),
            (empty, empty),
            (skipped, skipped),
            (executed, "truncated"),
            (None, executed),
            (executed, None),
        ):

            def swift(command, check, reports=reports):
                path = Path(command[command.index("--xunit-output") + 1])
                for name, report in zip(("tests.xml", "tests-swift-testing.xml"), reports):
                    if report is not None:
                        path.with_name(name).write_text(report)
                return subprocess.CompletedProcess(command, 0)

            with (
                self.subTest(reports=reports),
                patch.object(sys, "argv", ["core-test.py", "DefinitelyMisspelledTests"]),
                patch.object(module.subprocess, "run", side_effect=swift),
            ):
                self.assertEqual(module.main(), 1)

    def test_swift_testing_sidecar_is_counted_and_failure_status_is_preserved(self):
        def swift(command, check):
            path = Path(command[command.index("--xunit-output") + 1])
            path.write_text('<testsuites><testsuite tests="0"/></testsuites>')
            path.with_name("tests-swift-testing.xml").write_text(
                '<testsuites><testsuite><testcase name="actual"/><testcase name="gated"><skipped/></testcase></testsuite></testsuites>'
            )
            return subprocess.CompletedProcess(command, 0)

        with (
            redirect_stdout(io.StringIO()) as output,
            patch.object(sys, "argv", ["core-test.py", "ActualTests"]),
            patch.object(module.subprocess, "run", side_effect=swift),
        ):
            self.assertEqual(module.main(), 0)
            self.assertIn("1 tests executed, 1 skipped", output.getvalue())
        with (
            patch.object(sys, "argv", ["core-test.py", "ActualTests"]),
            patch.object(
                module.subprocess,
                "run",
                return_value=subprocess.CompletedProcess([], 65),
            ),
        ):
            self.assertEqual(module.main(), 65)
