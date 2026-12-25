#!/usr/bin/env python3
"""Run deterministic gateway gates, reusing each lane whose verified worker inputs are unchanged. `cargo` runs the Rust gates alone on any host; `rust-inputs` writes the selected committed Git tree records for hosted Rust gate reuse."""

import hashlib
import json
import os
import platform
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path

from build_artifacts import fingerprint
from concurrent_lanes import run_lanes

ROOT = Path(__file__).resolve().parents[1]
APP_SOURCES = (
    "RemoteCoder",
    "RemoteCoder.xcodeproj",
    "RemoteCoderLiveActivities",
    "RemoteCoderLocationPushService",
    "RemoteCoderNotificationService",
    "RemoteCoderShareExtension",
    "RemoteCoderMacTests",
    "RemoteCoderTestSupport",
    "RemoteCoderTests",
    "Core",
    "Shared",
    "Config",
    "web-client",
)
TOOLING_TESTS = ("agent-calls/tests/", "dev-tools/tests/", "scripts/tests/")
RUST_PROSE = frozenset(
    {
        "AGENTS.md",
        "CONTRIBUTING.md",
        "PRIVACY.md",
        "README.md",
        "SECURITY.md",
        "docs/web-parity.html",
    }
)
TOOLING = (
    ("scripts", ["just", "gateway-script-check"]),
    ("pythonTests", ["just", "scripts-test-local"]),
    ("devToolsTests", ["just", "dev-tools-test-local"]),
    ("agentCallTests", ["just", "agent-calls-test-local"]),
)
CARGO = (
    (
        "format",
        ["cargo", "fmt", "--manifest-path", "host-daemon-rs/Cargo.toml", "--check"],
    ),
    (
        "clippy",
        [
            "cargo",
            "clippy",
            "--manifest-path",
            "host-daemon-rs/Cargo.toml",
            "--locked",
            "--all-targets",
            "--all-features",
            "--",
            "-D",
            "warnings",
        ],
    ),
    (
        "rustTests",
        ["cargo", "nextest", "run", "--manifest-path", "host-daemon-rs/Cargo.toml", "--locked"],
    ),
)


def rust_input(name: str, plain_file: bool) -> bool:
    if name.partition("/")[0] in APP_SOURCES or name.startswith(TOOLING_TESTS):
        return False
    return not (
        plain_file
        and (name in RUST_PROSE or (name.startswith("docs/") and name.endswith(".md")))
    )


def rust_tree_inputs(root: Path) -> bytes:
    tree = subprocess.check_output(["git", "ls-tree", "-rz", "HEAD"], cwd=root)
    records = []
    for record in tree.split(b"\0"):
        if not record:
            continue
        metadata, name = record.split(b"\t", 1)
        if rust_input(os.fsdecode(name), metadata.startswith(b"100644 ")):
            records.append(record)
    return b"\0".join(records)


def tool_identities(environment):
    identities = {}
    for name in ("just", "git", "bash", "zsh", "plutil", "uv"):
        executable = shutil.which(name, path=environment.get("PATH"))
        if executable is None:
            raise ValueError(f"Required gateway check tool is unavailable: {name}")
        path = Path(executable).resolve()
        identities[name] = {
            "path": str(path),
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        }
    return identities


def lane_keys(provenance, environment):
    # Only a worker-verified immutable snapshot can produce reusable evidence.
    if not provenance or not environment.get("CARGO_TARGET_DIR"):
        return {}
    manifest = json.loads(Path(provenance).read_text())
    cargo_home = Path(environment.get("CARGO_HOME", str(Path.home() / ".cargo")))
    configuration = []
    for name in ("config", "config.toml"):
        path = cargo_home / name
        configuration.append(
            hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None
        )
    compiler_environment = {
        key: value
        for key, value in environment.items()
        if key.startswith(("CARGO_", "NEXTEST_", "RUST", "SCCACHE_"))
        or key
        in (
            "DEVELOPER_DIR",
            "SDKROOT",
            "PATH",
            "CC",
            "CXX",
            "CFLAGS",
            "CXXFLAGS",
            "LDFLAGS",
            "RC_RELEASE_VERSION",
            "RC_SOURCE_COMMIT",
            "RC_SOURCE_MODIFIED",
        )
    }
    toolchain = {
        "tools": tool_identities(environment),
        "python": sys.version,
        "platform": platform.platform(),
        "rustc": subprocess.check_output(["rustc", "-Vv"], text=True),
        "cargo": subprocess.check_output(["cargo", "-V"], text=True),
        "clippy": subprocess.check_output(["cargo", "clippy", "-V"], text=True),
        "configuration": configuration,
        "environment": compiler_environment,
    }
    gateway_files = []
    for name in manifest["files"]:
        mode = (ROOT / name).lstat().st_mode
        if rust_input(name, stat.S_ISREG(mode) and not mode & 0o111):
            gateway_files.append(name)
    sources = {
        "tooling": (manifest["sourceFingerprint"], TOOLING),
        "cargo": (fingerprint(ROOT, gateway_files), CARGO),
    }
    # Environment/configuration content never reaches a log or receipt.
    return {
        lane: hashlib.sha256(
            json.dumps(
                {"source": source, "commands": commands, **toolchain}, sort_keys=True
            ).encode()
        ).hexdigest()
        for lane, (source, commands) in sources.items()
    }


def main(lane=None):
    if lane == "rust-inputs":
        sys.stdout.buffer.write(rust_tree_inputs(ROOT))
        return 0
    if lane not in (None, "cargo"):
        raise SystemExit("usage: gateway-check.py [cargo|rust-inputs]")
    os.environ.setdefault("NEXTEST_TEST_THREADS", os.environ.get("EMIL_BUILD_JOBS", "4"))
    if lane:
        return run_lanes({"cargo": CARGO}, ROOT)
    lanes = {"tooling": TOOLING, "cargo": CARGO}
    keys = lane_keys(os.environ.get("RC_BUILD_PROVENANCE"), os.environ)
    cache = (
        Path(os.environ.get("CARGO_TARGET_DIR", ROOT / "host-daemon-rs/target"))
        / "gateway-check.json"
    )
    stages_path = os.environ.get("RC_BUILD_STAGES")

    def record(value):
        if stages_path:
            with Path(stages_path).open("a") as stream:
                stream.write(json.dumps(value) + "\n")

    def store(evidence):
        if not evidence:
            cache.unlink(missing_ok=True)
            return
        cache.parent.mkdir(parents=True, exist_ok=True)
        temporary = cache.with_suffix(".tmp")
        temporary.write_text(json.dumps(evidence) + "\n")
        temporary.replace(cache)

    try:
        previous = json.loads(cache.read_text())
    except (OSError, ValueError):
        previous = {}
    reused = {}
    if os.environ.get("RC_FORCE_CHECKS") != "1":
        for name in keys:
            evidence = previous.get(name)
            if isinstance(evidence, dict) and evidence.get("inputKey") == keys[name]:
                reused[name] = evidence
    for name, evidence in reused.items():
        print(
            f"Reusing successful {name} checks: their source and toolchain are unchanged",
            flush=True,
        )
        record(
            {"stage": "gatewayChecks", "lane": name, "reused": True, "evidence": evidence}
        )
    # A forced or changed-input failure must invalidate older success evidence.
    store(reused)
    pending = {name: steps for name, steps in lanes.items() if name not in reused}
    if not pending:
        return 0
    status = run_lanes(
        pending,
        ROOT,
        lambda name, seconds, code: record(
            {"stage": name, "seconds": seconds, "exitCode": code}
        ),
    )
    if status:
        return status
    build = (
        json.loads(Path(os.environ["RC_BUILD_PROVENANCE"]).read_text())["buildId"]
        if keys
        else None
    )
    passed = {
        name: {"inputKey": keys[name], "passedAt": time.time(), "buildId": build}
        for name in pending
        if name in keys
    }
    store(reused | passed)
    for name, evidence in passed.items():
        record(
            {"stage": "gatewayChecks", "lane": name, "reused": False, "evidence": evidence}
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(*sys.argv[1:]))
