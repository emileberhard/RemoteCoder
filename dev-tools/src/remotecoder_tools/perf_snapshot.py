import argparse
import contextlib
import json
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from build_support import device_lease_path, file_lease  # noqa: E402

SUPPORT = "Library/Application Support/RemoteCoder"
HOST_FILES = ("session-index.json", "codex-session-metadata.json")
MANIFEST = "manifest.json"


def devicectl(*arguments: str) -> dict:
    answer = subprocess.run(["xcrun", "devicectl", "-q", "-j", "-", *arguments], check=False, capture_output=True, text=True)
    if answer.returncode:
        raise SystemExit(f"devicectl {' '.join(arguments[:3])} failed: {answer.stderr.strip()[-600:]}")
    return json.loads(answer.stdout)["result"]


def container(device: str, bundle: str) -> list[str]:
    return ["--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundle]


def folders(host: str) -> tuple[str, ...]:
    return f"conversations-v1/{host}", f"hosts/{host}", f"codex-thread-history/{host}.json"


def holds_unsent_work(database: Path) -> bool:
    with contextlib.closing(sqlite3.connect(f"file:{database}?mode=ro", uri=True)) as connection:
        return connection.execute("select 1 from records where key like 'submission:%' limit 1").fetchone() is not None


def keep_conversations(source: Path, destination: Path) -> tuple[int, int]:
    databases = sorted(source.glob("*.sqlite"))
    with ThreadPoolExecutor() as pool:
        unsent = {database.stem for database, found in zip(databases, pool.map(holds_unsent_work, databases), strict=True) if found}
    destination.mkdir(parents=True)
    for file in source.iterdir():
        conversation = file.name.split(".")[0]
        if file.is_file() and conversation not in unsent and not file.name.endswith("-shm"):
            shutil.copy2(file, destination / file.name)
    return len(databases) - len(unsent), len(unsent)


def capture(device: str, bundle: str, host: str, output: Path) -> None:
    if output.exists():
        raise SystemExit(f"{output} exists; choose a new directory for each capture")
    with tempfile.TemporaryDirectory(prefix="perf-snapshot-") as scratch:
        raw = Path(scratch)
        conversations, hosts, threads = folders(host)
        for source in (conversations, hosts, threads):
            (raw / source).parent.mkdir(parents=True, exist_ok=True)
            devicectl("device", "copy", "from", *container(device, bundle), "--source", f"{SUPPORT}/{source}", "--destination", str(raw / source))
        kept, unsent = keep_conversations(raw / conversations, output / conversations)
        (output / hosts).mkdir(parents=True)
        for name in HOST_FILES:
            if (raw / hosts / name).exists():
                shutil.copy2(raw / hosts / name, output / hosts / name)
        (output / threads).parent.mkdir(parents=True)
        shutil.copy2(raw / threads, output / threads)
    installed = devicectl("device", "info", "apps", "--device", device, "--bundle-id", bundle)["apps"]
    manifest = {
        "capturedAt": datetime.now(UTC).isoformat(timespec="seconds"),
        "appVersion": installed[0].get("version") if installed else None,
        "host": host,
        "conversations": kept,
        "omittedWithUnsentWork": unsent,
    }
    (output / MANIFEST).write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps(manifest))


def install(device: str, bundle: str, snapshot: Path) -> None:
    from maintainer_config import load

    if device not in load().get("testDeviceUDIDs", []):
        raise SystemExit("install writes only to a UDID in the maintainer configuration's testDeviceUDIDs")
    manifest = json.loads((snapshot / MANIFEST).read_text())
    with file_lease(device_lease_path(device)):
        for process in devicectl("device", "info", "processes", "--device", device)["runningProcesses"]:
            if process.get("executable", "").endswith(".app/RemoteCoder"):
                devicectl("device", "process", "terminate", "--device", device, "--pid", str(process["processIdentifier"]))
        for source in folders(manifest["host"]):
            devicectl("device", "copy", "to", *container(device, bundle), "--source", str(snapshot / source), "--destination", f"{SUPPORT}/{source}")
    print(json.dumps(manifest))


def host_identifier(value: str) -> str:
    return str(uuid.UUID(value)).upper()


def main() -> None:
    parser = argparse.ArgumentParser(description="Copy one phone's saved chats into a private snapshot, or put a snapshot on a test device.")
    parser.add_argument("--device", required=True, help="exact device UDID")
    parser.add_argument("--bundle", required=True)
    commands = parser.add_subparsers(dest="command", required=True)
    capturing = commands.add_parser("capture", help="read one host's chats without changing the phone; chats with unsent work are left out")
    capturing.add_argument("--host", required=True, type=host_identifier)
    capturing.add_argument("output", type=Path)
    installing = commands.add_parser("install", help="add a snapshot to a test device's app; the app migrates it on launch")
    installing.add_argument("snapshot", type=Path)
    options = parser.parse_args()
    if options.command == "capture":
        capture(options.device, options.bundle, options.host, options.output)
    else:
        install(options.device, options.bundle, options.snapshot)


if __name__ == "__main__":
    main()
