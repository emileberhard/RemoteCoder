import fcntl
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import build_cache as cache
import build_support as support
from git_fixtures import init_repository
from script_loader import load_script

runner = load_script("remote-build.py")


@unittest.skipUnless(sys.platform == "darwin", "Case aliases need the case-insensitive filesystem of a Mac")
class SourceIdentityTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.source = self.root / "SourceCase"
        self.source.mkdir()
        self.alias = self.root / "sourcecase"
        self.enterContext(patch.object(Path, "home", return_value=self.root))
        self.cache = self.root / "Library/Caches/RemoteCoder-Build"
        init_repository(self.source)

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
        init_repository(other)
        self.assertNotEqual(support.source_lease_path(other), alias_lease)
        source, alias, different = (
            runner.source_manifest(root, "tools-test", [])["worktreeId"]
            for root in (self.source, self.alias, other)
        )
        self.assertEqual(source, alias)
        self.assertNotEqual(source, different)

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
        payload = path / "Build/Intermediates.noindex/object.o"
        payload.parent.mkdir(parents=True)
        payload.write_bytes(b"compiler" * 1024)
        policy = cache.CachePolicy(512, 259200, 172800, 0, 1, 0, 0, True, 86400)
        with patch.object(cache, "_open_file_snapshot", return_value=([], None)):
            result = cache.compilation_admission(self.cache, policy, entries, {alias}, preview=False)
        self.assertEqual(
            [(item["path"], item["reason"]) for item in result["protected"]], [(str(path), "current")]
        )
        self.assertTrue(payload.is_file())
