import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from git_fixtures import commit_index

ROOT = Path(__file__).resolve().parents[2]


class PipelineRecipesTests(unittest.TestCase):
    def test_fork_command_runs_locally_without_ssh(self):
        command = """import fcntl,json,os,sys
from pathlib import Path
cache = Path(sys.argv[1])
with (cache / 'build.lock').open('a') as lease:
    try:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        pass
    else:
        raise AssertionError('compilation lost build.lock ownership')
[record] = (cache.parent / 'leases/compilation').glob('*.json')
Path(sys.argv[2]).write_text(json.dumps({'source': Path('fixture.txt').read_text(), 'record': json.loads(record.read_text())}))
os.utime(cache / 'build.lock', (1, 1))
sys.exit(int(sys.argv[3]))
"""
        for status in (0, 7):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary).resolve()
                for name in ("justfile", ".xcode-version"):
                    shutil.copy2(ROOT / name, root / name)
                tools = root / "scripts"
                tools.mkdir()
                for name in ("build-host", "build_hosts.py", "maintainer_config.py", "build_support.py", "job_power.py", "process_group.py", "build_cache.py", "codex-cache.py", "rsync-source.py"):
                    shutil.copy2(ROOT / "scripts" / name, tools / name)
                (tools / "rusty-v8-artifacts.py").write_text("")
                source = root / "fork/codex-rs"
                source.mkdir(parents=True)
                (source / "fixture.txt").write_text("local fork source")
                subprocess.run(["git", "init", "-q", str(source.parent)], check=True)
                subprocess.run(["git", "-C", str(source.parent), "add", "."], check=True)
                commit = commit_index(source.parent, "Fixture source")
                expected = "local fork source"
                if status:
                    expected += " with changes"
                    (source / "fixture.txt").write_text(expected)
                home = root / "home"
                home.mkdir()
                cache = home / "Library/Caches/RemoteCoder-Build/codex-fork-check"
                active_path = root / "active.json"
                bin_dir = root / "bin"
                bin_dir.mkdir()
                (bin_dir / "bash").symlink_to("/bin/bash")
                result = subprocess.run(
                    ["just", "codex-fork-run", str(source.parent), sys.executable, "-c", command,
                     str(cache), str(active_path), str(status)],
                    cwd=root,
                    env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "HOME": str(home), "RC_GATEWAY_BUILD_HOST": "local", "ZDOTDIR": str(root)},
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(result.returncode, status, result.stderr)
                active = json.loads(active_path.read_text())
                self.assertEqual(active["source"], expected)
                self.assertGreater((cache / "build.lock").stat().st_mtime, 1)
                self.assertEqual(list((cache / "runs").iterdir()), [])
                [record_path] = (cache.parent / "leases/compilation").glob("*.json")
                running, finished = active["record"], json.loads(record_path.read_text())
                self.assertTrue(running["active"])
                self.assertIsNone(running["completedAt"])
                self.assertFalse(finished["active"])
                self.assertGreaterEqual(finished["completedAt"], running["lastUsed"])
                for record in (running, finished):
                    self.assertEqual(record["schemaVersion"], 2)
                    self.assertEqual(record["path"], str(cache / "target"))
                    self.assertEqual(record["sourceCommit"], commit)
                    self.assertEqual(record["sourceModified"], status != 0)

    def test_build_gates_preserve_architecture_status_and_per_invocation_evidence(self):
        fixture = ROOT / "scripts/tests/fixtures/xcode/exit-zero.txt"
        for recipe, mode, expected in (
            ("ios-build-local", "fresh", 0),
            ("ios-build-local", "stale", 1),
            ("ios-build-local", "native-failure", 65),
            ("mac-harness-build-local", "warning", 0),
        ):
            with (
                self.subTest(recipe=recipe, mode=mode),
                tempfile.TemporaryDirectory() as temporary,
            ):
                root = Path(temporary)
                for name in ("justfile", ".xcode-version"):
                    shutil.copy2(ROOT / name, root / name)
                (root / "scripts").mkdir()
                for name in ("build-host", "xcode_build.py", "maintainer_config.py"):
                    shutil.copy2(ROOT / "scripts" / name, root / "scripts" / name)
                bin_dir = root / "bin"
                bin_dir.mkdir()
                (bin_dir / "xcodebuild").write_text(
                    f"#!{sys.executable}\n"
                    + """import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with Path('arguments.jsonl').open('a') as stream:
    stream.write(json.dumps(args) + '\\n')
scheme = args[args.index('-scheme') + 1]
derived = Path(args[args.index('-derivedDataPath') + 1])
product = derived / 'Build/Products/Debug-iphonesimulator/RemoteCoder.app/PlugIns/RemoteCoderTests.xctest/RemoteCoderTests'
product.parent.mkdir(parents=True, exist_ok=True)
product.write_text(scheme)
if os.environ['FIXTURE_MODE'] == 'stale':
    os.utime(product, (0, 0))
log = Path(os.environ['XCODE_LOG_FIXTURE']).read_text().replace('/recorded/', str(Path.cwd()) + '/')
print(log, end='')
sys.exit(65 if os.environ['FIXTURE_MODE'] == 'native-failure' else 0)
"""
                )
                for path in bin_dir.iterdir():
                    path.chmod(0o755)
                derived = root / "derived"
                stages_path = root / "stages.jsonl"
                environment = {
                    k: v for k, v in os.environ.items() if k not in ("BASH_ENV", "ENV")
                } | {
                    "ZDOTDIR": str(root),
                    "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
                    "RC_DERIVED_DATA": str(derived),
                    "RC_COMPILATION_OWNER": "1",
                    "RC_BUILD_STAGES": str(stages_path),
                    "XCODE_LOG_FIXTURE": str(
                        ROOT / "scripts/tests/fixtures/xcode/warning-success.txt"
                        if mode == "warning"
                        else fixture
                    ),
                    "FIXTURE_MODE": mode,
                }
                result = subprocess.run(
                    ["just", recipe],
                    cwd=root,
                    env=environment,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                commands = [
                    json.loads(line)
                    for line in (root / "arguments.jsonl").read_text().splitlines()
                ]
                ios = recipe == "ios-build-local"
                self.assertEqual(len(commands), 1)
                if not ios:
                    [command] = commands
                    output = Path(command[command.index("-derivedDataPath") + 1])
                    self.assertTrue(output.is_relative_to(derived / "Build/Intermediates.noindex"))
                    self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RC_PERF_HARNESS", command)
                if expected == 65:
                    self.assertNotEqual(result.returncode, 0)
                else:
                    self.assertEqual(result.returncode, expected, result.stderr)
                stages = [
                    json.loads(line) for line in stages_path.read_text().splitlines()
                ]
                self.assertEqual(
                    [stage["exitCode"] for stage in stages],
                    [expected],
                )
                self.assertEqual(
                    [stage["stage"] for stage in stages],
                    ["iosCompile" if ios else "macCompile"],
                )
                self.assertEqual(
                    len(stages[0]["xcodeExitZeroDiagnostics"]),
                    0 if mode == "warning" else 7,
                )
                if mode == "stale":
                    self.assertIn("missing or stale", result.stderr)

    def test_multiple_simulator_selectors_reach_one_verified_test_invocation(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shutil.copy2(ROOT / "justfile", root / "justfile")
            shutil.copy2(ROOT / ".xcode-version", root / ".xcode-version")
            (root / "scripts").mkdir(exist_ok=True)
            shutil.copy2(ROOT / "scripts/build-host", root / "scripts/build-host")
            shutil.copy2(ROOT / "scripts/maintainer_config.py", root / "scripts/maintainer_config.py")
            shutil.copy2(ROOT / "scripts/run-logged", root / "scripts/run-logged")
            for helper in (
                "hosted-tests.py",
                "test_execution.py",
                "xcode_build.py",
                "verify-simulator-app.py",
                "xcode_settings.py",
            ):
                shutil.copy2(ROOT / "scripts" / helper, root / "scripts" / helper)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            extensions = [
                "RemoteCoderLiveActivities",
                "RemoteCoderNotificationService",
                "RemoteCoderLocationPushService",
            ]
            (root / "project.json").write_text(
                json.dumps(
                    {
                        "targets": [
                            {
                                "name": "RemoteCoder",
                                "build-settings": {"PRODUCT_BUNDLE_IDENTIFIER": "$(RC_BUNDLE_ID)"},
                                "dependencies": [
                                    name for name in extensions
                                ],
                            },
                            *[
                                {
                                    "name": name,
                                    "product-type": "app-extension",
                                    "build-settings": {"PRODUCT_BUNDLE_IDENTIFIER": "$(RC_BUNDLE_ID)." + name},
                                }
                                for name in extensions
                            ],
                        ]
                    }
                )
            )
            (root / "RemoteCoder.xcodeproj").mkdir()
            shutil.copy2(root / "project.json", root / "RemoteCoder.xcodeproj/project.xcproj")
            for target in (
                "RemoteCoder",
                "RemoteCoderLiveActivities",
                "RemoteCoderNotificationService",
                "RemoteCoderLocationPushService",
            ):
                source = ROOT / (
                    "RemoteCoder/Entitlements/RemoteCoder.Debug.entitlements"
                    if target == "RemoteCoder"
                    else f"{target}/{target}.entitlements"
                )
                destination = root / source.relative_to(ROOT)
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
            (bin_dir / "xcodebuild").write_text(
                f"#!{sys.executable}\n"
                + """import json, os, plistlib, re, shutil, sys
from pathlib import Path
args = sys.argv[1:]
with Path('arguments.jsonl').open('a') as output:
    output.write(json.dumps(args) + '\\n')
settings = {'RC_BUNDLE_ID': 'example.fixture', 'RC_APP_GROUP': 'group.example.fixture', 'RC_DICTATION_RECENT_APP_GROUP': 'group.example.fixture.dictations', 'RC_ICLOUD_CONTAINER': 'iCloud.example.fixture', 'RC_ICLOUD_ENVIRONMENT': 'Production'}
if '-showBuildSettings' in args:
    if os.environ.get('SIGNING_FIXTURE_FAILURE') == 'settingsFailed':
        sys.exit(42)
    targets = json.loads(Path('project.json').read_text())['targets']
    targets.append(targets[0])
    if '-alltargets' not in args:
        targets = [targets[0]]
    entries = [{'target': target['name'], 'buildSettings': settings} for target in targets]
    if os.environ.get('SIGNING_FIXTURE_FAILURE') == 'conflictingSettings':
        entries[-1] = {'target': 'RemoteCoder', 'buildSettings': settings | {'RC_BUNDLE_ID': 'conflicting.identity'}}
    print(json.dumps(entries))
    sys.exit(0)
if 'build-for-testing' in args:
    app = Path(args[args.index('-derivedDataPath') + 1]) / 'Build/Products/Debug-iphonesimulator/RemoteCoder.app'
    shutil.rmtree(app, ignore_errors=True)
    app.parents[1].mkdir(parents=True, exist_ok=True)
    (app.parents[1] / 'RemoteCoder_iphonesimulator27.2-arm64.xctestrun').touch()
    failure = os.environ.get('SIGNING_FIXTURE_FAILURE')
    targets = ['RemoteCoder', 'RemoteCoderLiveActivities', 'RemoteCoderNotificationService', 'RemoteCoderLocationPushService']
    if failure == 'unexpectedExtension':
        targets.append('Unexpected')
    for target in targets:
        bundle = app if target == 'RemoteCoder' else app / 'PlugIns' / (target + '.appex')
        if failure == 'missingExtension:' + target:
            shutil.rmtree(bundle, ignore_errors=True)
            continue
        bundle.mkdir(parents=True, exist_ok=True)
        info = {'CFBundleIdentifier': settings['RC_BUNDLE_ID'] + ('' if target == 'RemoteCoder' else '.' + target), 'CFBundleExecutable': target}
        if failure == 'wrongBundleId:' + target:
            info['CFBundleIdentifier'] = 'incorrect.bundle.' + target
        if target == 'RemoteCoder':
            info['NSSupportsLiveActivities'] = failure != 'liveActivities'
            if failure == 'bundleId':
                info.pop('CFBundleIdentifier')
        if target == 'RemoteCoderLiveActivities':
            info['NSExtension'] = {'NSExtensionPointIdentifier': 'com.apple.widgetkit-extension'}
        (bundle / 'Info.plist').write_bytes(plistlib.dumps(info))
        declaration = Path('RemoteCoder/Entitlements/RemoteCoder.Debug.entitlements') if target == 'RemoteCoder' else Path(target) / (target + '.entitlements')
        if target == 'Unexpected':
            declaration.parent.mkdir(parents=True, exist_ok=True)
            declaration.write_bytes(plistlib.dumps({}))
        resolved = re.sub(r'\\$\\(([^)]+)\\)', lambda match: settings[match[1]], declaration.read_text())
        signed = plistlib.loads(resolved.encode())
        if failure == 'aps' and target == 'RemoteCoder':
            signed.pop('aps-environment')
        if failure == 'extensionEntitlements' and target == 'RemoteCoderLiveActivities':
            signed.clear()
        (bundle / 'simulator-entitlements.plist').write_bytes(plistlib.dumps(signed) + b'\\0' * 8)
if '-resultBundlePath' in args:
    Path('test-launched').touch()
    bundle = Path(args[args.index('-resultBundlePath') + 1])
    bundle.mkdir()
    (bundle / 'summary.json').write_text(json.dumps(dict(totalTestCount=int(os.environ.get('TEST_TOTAL_TESTS', '1')), skippedTests=0, failedTests=0, result='Passed')))
"""
            )
            (bin_dir / "codesign").write_text(
                f"#!{sys.executable}\n"
                + """import os, plistlib, sys
from pathlib import Path
bundle = Path(sys.argv[-1])
if '--entitlements' in sys.argv:
    sys.stdout.buffer.write(plistlib.dumps({}))
elif '--display' in sys.argv:
    identifier = plistlib.loads((bundle / 'Info.plist').read_bytes())['CFBundleIdentifier']
    print('Identifier=' + identifier, file=sys.stderr)
    print('Signature=adhoc', file=sys.stderr)
    if os.environ.get('SIGNING_FIXTURE_FAILURE') == 'signature':
        print('Info.plist=not bound', file=sys.stderr)
"""
            )
            (bin_dir / "xcrun").write_text(
                f"#!{sys.executable}\n"
                + """import sys
from pathlib import Path
if sys.argv[1] == 'otool':
    payload = (Path(sys.argv[-1]).parent / 'simulator-entitlements.plist').read_bytes()
    for offset in range(0, len(payload), 16):
        words = [payload[index:index + 4][::-1].hex() for index in range(offset, min(offset + 16, len(payload)), 4)]
        print(format(4096 + offset, '016x') + ' ' + ' '.join(words))
else:
    print(Path(sys.argv[sys.argv.index('--path') + 1]).joinpath('summary.json').read_text())
"""
            )
            for p in bin_dir.iterdir():
                p.chmod(0o755)
            selectors = [
                "RemoteCoderTests/AccountIsolationTests",
                "RemoteCoderTests/ChatSettingsTests",
            ]
            environment = {
                k: v for k, v in os.environ.items() if k not in ("BASH_ENV", "ENV")
            } | {
                "HOME": str(root),
                "ZDOTDIR": str(root),
                "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
                "RC_IOS_SIMULATOR": "Fixture iPhone",
                "RC_BUILD_PROVENANCE": str(root / "source.json"),
                "RC_DERIVED_DATA": str(root / "derived"),
                "RC_COMPILATION_OWNER": "1",
            }
            subprocess.run(
                ["just", "ios-simulator-test-local", *selectors],
                cwd=root,
                env=environment,
                capture_output=True,
                check=True,
            )
            commands = [
                json.loads(line)
                for line in (root / "arguments.jsonl").read_text().splitlines()
            ]
            arguments = commands[-1]
            self.assertEqual(len(commands), 3)
            settings, build = commands[:2]
            self.assertIn("build-for-testing", build)
            self.assertIn("-showBuildSettings", settings)
            self.assertIn("-alltargets", settings)
            self.assertEqual(settings[settings.index("-project") + 1], "RemoteCoder.xcodeproj")
            self.assertIn("test-without-building", commands[2])
            self.assertNotIn("-showBuildSettings", commands[2])
            self.assertEqual(arguments[arguments.index("-xctestrun") + 1],
                str(root / "derived/Build/Products/RemoteCoder_iphonesimulator27.2-arm64.xctestrun"))
            self.assertEqual(arguments[arguments.index("-derivedDataPath") + 1], str(root / "derived"))
            self.assertNotIn("-project", arguments)
            self.assertEqual(arguments[arguments.index("-destination") + 1], build[build.index("-destination") + 1])
            self.assertEqual(
                [a for a in arguments if a.startswith("-only-testing:")],
                ["-only-testing:" + s for s in selectors],
            )
            negative = subprocess.run(
                [
                    "just",
                    "ios-simulator-test-local",
                    "RemoteCoderTests/ChatHistoryReadTests/notATest",
                ],
                cwd=root,
                env=environment | {"TEST_TOTAL_TESTS": "0"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(negative.returncode, 0)
            self.assertIn("No test execution was verified", negative.stdout)
            for failure in (
                "aps",
                "missingExtension:RemoteCoderLiveActivities",
                "unexpectedExtension",
                "wrongBundleId:RemoteCoder",
                "wrongBundleId:RemoteCoderLiveActivities",
                "bundleId",
                "liveActivities",
                "signature",
                "extensionEntitlements",
                "conflictingSettings",
            ):
                with self.subTest(failure=failure):
                    (root / "test-launched").unlink(missing_ok=True)
                    rejected = subprocess.run(
                        ["just", "ios-simulator-test-local", *selectors],
                        cwd=root,
                        env=environment | {"SIGNING_FIXTURE_FAILURE": failure},
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertNotEqual(rejected.returncode, 0, rejected.stdout)
                    self.assertFalse((root / "test-launched").exists())
                    self.assertIn(
                        "Hosted simulator app validation failed", rejected.stderr
                    )
                    self.assertIn("tests were not launched", rejected.stderr)

            (root / "arguments.jsonl").unlink()
            rejected = subprocess.run(
                ["just", "ios-simulator-test-local", *selectors],
                cwd=root,
                env=environment | {"SIGNING_FIXTURE_FAILURE": "settingsFailed"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(rejected.returncode, 0)
            commands = [
                json.loads(line)
                for line in (root / "arguments.jsonl").read_text().splitlines()
            ]
            self.assertEqual(len(commands), 1)
            self.assertIn("-showBuildSettings", commands[0])

    def test_controllers_resolve_their_helpers_with_safe_python_imports(self):
        for name in ("codex-build.py", "remote-build.py"):
            with self.subTest(name=name):
                result = subprocess.run(
                    [sys.executable, str(ROOT / "scripts" / name), "--help"],
                    cwd=Path(tempfile.gettempdir()),
                    env=os.environ | {"PYTHONSAFEPATH": "1"},
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
