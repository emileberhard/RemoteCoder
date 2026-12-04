import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
spec = importlib.util.spec_from_file_location(
    "gateway_check", SCRIPTS / "gateway-check.py"
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class GatewayEvidenceTests(unittest.TestCase):
    def keys(self, root, env):
        files = sorted(
            path.relative_to(root / "source").as_posix()
            for path in (root / "source").rglob("*")
            if path.is_file()
        )
        (root / "source.json").write_text(
            json.dumps(
                {
                    "files": files,
                    "sourceFingerprint": module.fingerprint(root / "source", files),
                }
            )
        )
        return module.lane_keys(root / "source.json", env)

    def test_changed_compiler_configuration_or_source_invalidates_evidence(self):
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.object(module.platform, "platform", return_value="test-host"),
            patch.object(module, "ROOT", Path(temporary) / "source"),
        ):
            root = Path(temporary)
            (root / "source/host-daemon-rs").mkdir(parents=True)
            (root / "source/RemoteCoder").mkdir()
            gateway = root / "source/host-daemon-rs/main.rs"
            app = root / "source/RemoteCoder/App.swift"
            gateway.write_text("first")
            app.write_text("first")
            env = {"CARGO_HOME": str(root), "CARGO_TARGET_DIR": str(root / "target")}
            with patch.object(
                module.subprocess, "check_output", return_value="compiler-1"
            ):
                original = self.keys(root, env)
                (root / "config.toml").write_text(
                    '[build]\nrustflags=["-Copt-level=2"]\n'
                )
                configured = self.keys(root, env)
                self.assertNotEqual(original["tooling"], configured["tooling"])
                self.assertNotEqual(original["cargo"], configured["cargo"])
                (root / "config.toml").unlink()
                app.write_text("second")
                app_changed = self.keys(root, env)
                self.assertNotEqual(original["tooling"], app_changed["tooling"])
                self.assertEqual(original["cargo"], app_changed["cargo"])
                gateway.write_text("second")
                self.assertNotEqual(original["cargo"], self.keys(root, env)["cargo"])
                app.write_text("first")
                gateway.write_text("first")
            with patch.object(
                module.subprocess, "check_output", return_value="compiler-2"
            ):
                replaced = self.keys(root, env)
                self.assertNotEqual(original["tooling"], replaced["tooling"])
                self.assertNotEqual(original["cargo"], replaced["cargo"])

    def test_only_lanes_with_changed_inputs_run(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cache = root / "gateway-check.json"
            provenance = root / "source.json"
            provenance.write_text(json.dumps({"buildId": "now"}))
            earlier = {"inputKey": "rust", "passedAt": 1, "buildId": "earlier"}
            cache.write_text(
                json.dumps(
                    {"tooling": {"inputKey": "old", "passedAt": 1}, "cargo": earlier}
                )
            )
            with (
                patch.dict(
                    os.environ,
                    {
                        "CARGO_TARGET_DIR": str(root),
                        "RC_BUILD_PROVENANCE": str(provenance),
                    },
                    clear=True,
                ),
                patch.object(
                    module, "lane_keys", return_value={"tooling": "new", "cargo": "rust"}
                ),
                patch.object(module, "run_lanes", return_value=0) as lanes,
            ):
                self.assertEqual(module.main(), 0)
                self.assertEqual(lanes.call_args.args[0], {"tooling": module.TOOLING})
                evidence = json.loads(cache.read_text())
                self.assertEqual(evidence["cargo"], earlier)
                self.assertEqual(evidence["tooling"]["inputKey"], "new")
                self.assertEqual(evidence["tooling"]["buildId"], "now")
                self.assertEqual(module.main(), 0)
                self.assertEqual(lanes.call_count, 1)

    def test_failure_keeps_only_the_reused_evidence(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cache = root / "gateway-check.json"
            earlier = {"inputKey": "rust", "passedAt": 1, "buildId": "earlier"}
            cache.write_text(
                json.dumps(
                    {"tooling": {"inputKey": "old", "passedAt": 1}, "cargo": earlier}
                )
            )
            with (
                patch.dict(os.environ, {"CARGO_TARGET_DIR": str(root)}, clear=True),
                patch.object(
                    module, "lane_keys", return_value={"tooling": "new", "cargo": "rust"}
                ),
                patch.object(module, "run_lanes", return_value=1),
            ):
                self.assertEqual(module.main(), 1)
                self.assertEqual(json.loads(cache.read_text()), {"cargo": earlier})

    def test_forced_failure_removes_previous_success(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cache = root / "gateway-check.json"
            cache.write_text(
                json.dumps(
                    {
                        "tooling": {"inputKey": "same", "passedAt": 1},
                        "cargo": {"inputKey": "same", "passedAt": 1},
                    }
                )
            )
            with (
                patch.dict(
                    os.environ,
                    {"CARGO_TARGET_DIR": str(root), "RC_FORCE_CHECKS": "1"},
                    clear=True,
                ),
                patch.object(
                    module, "lane_keys", return_value={"tooling": "same", "cargo": "same"}
                ),
                patch.object(module, "run_lanes", return_value=1) as lanes,
            ):
                self.assertEqual(module.main(), 1)
                self.assertEqual(set(lanes.call_args.args[0]), {"tooling", "cargo"})
                self.assertFalse(cache.exists())

    def test_cargo_runs_the_rust_gates_alone_and_never_reuses_evidence(self):
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.dict(os.environ, {"CARGO_TARGET_DIR": temporary}, clear=True),
            patch.object(module, "lane_keys", return_value={"cargo": "same"}) as key,
            patch.object(module, "run_lanes", return_value=3) as lanes,
        ):
            (Path(temporary) / "gateway-check.json").write_text(
                json.dumps({"cargo": {"inputKey": "same", "passedAt": 1}})
            )
            self.assertEqual(module.main("cargo"), 3)
        self.assertEqual(lanes.call_args.args[0], {"cargo": module.CARGO})
        key.assert_not_called()
