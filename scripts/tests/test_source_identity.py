import fcntl
import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import build_cache as cache
import build_support as support

spec = importlib.util.spec_from_file_location(
    "identity_remote_build", SCRIPTS / "remote-build.py"
)
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class SourceIdentityTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.source = self.root / "SourceCase"
        self.source.mkdir()
        self.alias = self.root / "sourcecase"
        if not self.alias.exists() or not self.alias.samefile(self.source):
            self.skipTest("Requires a case-insensitive filesystem")
        self.enterContext(patch.object(Path, "home", return_value=self.root))
        self.cache = self.root / "Library/Caches/RemoteCoder-Build"
        subprocess.run(["git", "init", "-q", str(self.source)], check=True)
        subprocess.run(["git", "-C", str(self.source), "config", "maintenance.auto", "false"], check=True)
        subprocess.run(["git", "-C", str(self.source), "config", "gc.auto", "0"], check=True)
        (self.source / ".xcode-version").write_text("27.0")
        subprocess.run(
            ["git", "-C", str(self.source), "add", ".xcode-version"], check=True
        )
        subprocess.run(
            [
                "git",
                "-C",
                str(self.source),
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.test",
                "commit",
                "-q",
                "-m",
                "fixture",
            ],
            check=True,
        )

    def test_private_config_is_carried_only_for_install_or_explicit_live_tests(self):
        relative = "RemoteCoder/Resources/RemoteCoderLocalConfig.json"
        config = self.source / relative
        config.parent.mkdir(parents=True)
        config.write_text('{"codexGatewayAuthToken":"synthetic-fixture"}')
        (self.source / ".gitignore").write_text(relative + "\n")
        for enabled in ("0", "1"):
            with patch.dict(os.environ, {"RC_LIVE_GATEWAY": enabled}):
                for kind in ("ios-install", "ios-simulator-test", "mac-build", "ios-archive"):
                    manifest = runner.source_manifest(self.source, kind, [])
                    allowed = kind == "ios-install" or (kind == "ios-simulator-test" and enabled == "1")
                    self.assertEqual(relative in manifest["files"], allowed, (kind, enabled))

    def test_a_case_alias_cannot_acquire_a_second_source_lease(self):
        with support.file_lease(support.source_lease_path(self.source)):
            alias_lease = support.source_lease_path(self.alias)
            with (
                alias_lease.open("a") as descriptor,
                self.assertRaises(BlockingIOError),
            ):
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(support.source_lease_path(self.source), alias_lease)
        other = self.root / "DifferentCheckout"
        other.mkdir()
        self.assertNotEqual(support.source_lease_path(other), alias_lease)

    def test_case_aliases_reuse_one_worker_mirror_and_receipt_identity(self):
        policy = cache.CachePolicy(
            512, 259200, 172800, 7200, 80 * 1024**3, 2, 0, False, 86400
        )
        mirrors = []
        identities = []

        def sync(command, **kwargs):
            self.assertEqual(command[0], "rsync")
            shutil.copytree(command[-2], command[-1], dirs_exist_ok=True)
            return subprocess.CompletedProcess(command, 0)

        def compile(command, repository, environment, output, descriptors):
            mirrors.append(repository)
            return 0

        for source in (self.source, self.alias):
            manifest = runner.source_manifest(source, "tools-test", [])
            run = self.cache / "runs" / manifest["buildId"]
            snapshot = run / "repo"
            snapshot.mkdir(parents=True)
            shutil.copy2(source / ".xcode-version", snapshot / ".xcode-version")
            (run / "source.json").write_text(json.dumps(manifest))
            with (
                patch.object(runner, "load_policy", return_value=policy),
                patch.object(runner.subprocess, "run", side_effect=sync),
                patch.object(runner, "run_owned", side_effect=compile),
            ):
                receipt = runner.worker(run)
            identities.append(receipt["worktreeId"])
            self.assertEqual(receipt["exitCode"], 0)
        self.assertEqual(identities[0], identities[1])
        self.assertEqual(mirrors[0], mirrors[1])
        other = self.root / "DifferentCheckout"
        shutil.copytree(self.source, other)
        self.assertNotEqual(
            runner.source_manifest(other, "tools-test", [])["worktreeId"], identities[0]
        )

    def test_case_aliases_share_compilation_records_and_inventory(self):
        path = self.cache / "worktrees/MirrorCase/ios/derived-fixture"
        path.mkdir(parents=True)
        alias = self.cache / "worktrees/mirrorcase/ios/derived-fixture"
        cache.record_compilation(
            self.cache,
            [alias],
            "fixture",
            False,
            {"sourceCommit": "fixture", "sourceModified": False},
        )
        record = cache.compilation_record(self.cache, path)
        self.assertEqual(record, cache.compilation_record(self.cache, alias))
        self.assertEqual(json.loads(record.read_text())["path"], str(path))
        entries = cache.compilation_directories(self.cache)
        self.assertEqual([entry.path for entry in entries], [path])
        environment = {"CARGO_TARGET_DIR": str(self.alias / "host-daemon-rs/target")}
        self.assertEqual(
            runner.recipe_environment(self.source, environment)["CARGO_TARGET_DIR"],
            "host-daemon-rs/target",
        )

    def test_current_cache_is_protected_when_requested_through_a_case_alias(self):
        mirror = self.cache / "worktrees/MirrorCase/ios"
        alias = self.cache / "worktrees/mirrorcase/ios"
        old = time.time() - 86400
        paths = []
        for name in ("derived-ios", "derived-mac"):
            path = mirror / name
            payload = path / "Build/Intermediates.noindex"
            payload.mkdir(parents=True)
            (payload / "object.o").write_bytes(b"compiler" * 1024)
            paths.append(path)
        with patch.object(cache.time, "time", return_value=old):
            cache.record_compilation(
                self.cache,
                [paths[0]],
                "one",
                False,
                {"sourceCommit": "fixture", "sourceModified": True},
            )
        with patch.object(cache.time, "time", return_value=old + 1):
            cache.record_compilation(
                self.cache,
                [paths[1]],
                "two",
                False,
                {"sourceCommit": "fixture", "sourceModified": True},
            )
        entries = cache.compilation_directories(self.cache)
        policy = cache.CachePolicy(512, 259200, 172800, 7200, 1, 1, 0, True, 86400)
        with patch.object(cache, "_open_files", return_value=False):
            result = cache.compilation_admission(
                self.cache,
                policy,
                entries,
                {alias / "derived-ios"},
                preview=False,
            )
        self.assertTrue((paths[0] / "Build/Intermediates.noindex/object.o").is_file())
        self.assertIn(
            {
                "path": str(paths[0]),
                "allocatedBytes": next(
                    item["allocatedBytes"]
                    for item in result["protected"]
                    if item["path"] == str(paths[0])
                ),
                "reason": "current",
            },
            result["protected"],
        )

    def test_local_install_cache_ignores_alias_spelled_inherited_pwd(self):
        provenance = self.root / "provenance.json"
        provenance.write_text("{}")
        selected = []
        original_run = subprocess.run

        def install(command, cwd, environment, output, leases):
            selected.append(
                original_run(
                    [
                        "/bin/bash",
                        "-c",
                        'printf "%s" "${RC_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData/RemoteCoder-27A-fixture-$(printf %s "$PWD" | shasum -a 256 | cut -c1-16)}"',
                    ],
                    cwd=cwd,
                    env=environment,
                    check=True,
                    capture_output=True,
                    text=True,
                ).stdout
            )
            return 0

        for source in (self.source, self.alias):
            with (
                patch.dict(
                    os.environ,
                    {
                        "HOME": str(self.root),
                        "PWD": str(source),
                        "RC_BUILD_PROVENANCE": str(provenance),
                    },
                    clear=True,
                ),
                patch.object(runner, "ROOT", support.canonical_path(source)),
                patch.object(
                    runner.socket, "gethostname", return_value="laptop"
                ),
                patch.object(
                    runner.subprocess,
                    "check_output",
                    return_value="Xcode 27\nBuild version 27A-fixture\n",
                ),
                patch.object(runner, "run_owned", side_effect=install),
                patch.object(sys, "argv", ["remote-build.py", "local-install"]),
                self.assertRaises(SystemExit) as status,
            ):
                runner.main()
            self.assertEqual(status.exception.code, 0)
        self.assertEqual(selected[0], selected[1])
        self.assertEqual(
            selected[0],
            str(
                self.root
                / "Library/Developer/Xcode/DerivedData"
                / (
                    "RemoteCoder-27A-fixture-"
                    + hashlib.sha256(str(self.source).encode()).hexdigest()[:16]
                )
            ),
        )
