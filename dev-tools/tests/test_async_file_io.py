import asyncio
import base64
import hashlib
import json
import threading
from contextlib import asynccontextmanager
from pathlib import Path
from types import SimpleNamespace

import httpx
import pytest

from remotecoder_tools import gateway_cli, probes
from remotecoder_tools.config import GatewayConfig
from remotecoder_tools.event_log import EventLogError, event_log


HANG_SECONDS = 60


class HeldHandle:
    def __init__(self, handle, release, on_write=lambda: None):
        self.handle = handle
        self.release = release
        self.on_write = on_write

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return self.handle.__exit__(*args)

    def write(self, line):
        self.on_write()
        assert self.release.wait(HANG_SECONDS), "test writer was not released"
        return self.handle.write(line)

    def flush(self):
        self.handle.flush()


@pytest.mark.parametrize("provider", ["codex", "claude"])
async def test_turn_sends_the_image_and_logs_ordered_events(tmp_path, monkeypatch, provider):
    image = tmp_path / "input.jpg"
    image.write_bytes(b"fixture-jpeg")
    log = tmp_path / "nested" / "events.jsonl"
    config = GatewayConfig("127.0.0.1", 1, "synthetic", "ws")
    observed_inputs = []
    observer = SimpleNamespace(callback=None)
    frame = {"method": "fixture/notification", "params": {"sequence": 1}}

    @asynccontextmanager
    async def connection(cfg, timeout_s, record):
        yield object(), {"method": "daemon/ready"}, lambda: None

    def observe(callback):
        observer.callback = callback

    async def turn(ws, **kwargs):
        observed_inputs.extend(kwargs["input_items"])
        kwargs["on_thread"]("exact-thread")
        kwargs["on_turn"]("exact-turn")
        if observer.callback:
            observer.callback(frame)
        kwargs["on_event"](frame)
        return SimpleNamespace(thread_id="exact-thread", turn_id="exact-turn", status="completed", error=None, assistant="")

    command = ["turn", "--prompt", "fixture"] if provider == "codex" else ["claude-turn", "fixture"]
    args = gateway_cli.build_parser().parse_args(command + ["--image-path", str(image), "--event-log", str(log)])
    with monkeypatch.context() as patches:
        patches.setattr(gateway_cli, "_resolve_config", lambda args: config)
        patches.setattr(gateway_cli, "_turn_connection", connection)
        patches.setattr(gateway_cli, "_reader", lambda ws: SimpleNamespace(observe=observe))
        patches.setattr(gateway_cli, "_run_gateway_turn", turn)
        operation = gateway_cli.cmd_turn if provider == "codex" else gateway_cli.cmd_claude_turn
        assert await operation(args) == 0
    assert observed_inputs[1] == {"type": "image", "url": "data:image/jpeg;base64," + base64.b64encode(b"fixture-jpeg").decode()}
    assert [json.loads(line) for line in log.read_text().splitlines()] == [
        {"type": "thread.started", "thread_id": "exact-thread"},
        {"type": "turn.started", "thread_id": "exact-thread", "turn_id": "exact-turn"},
        frame,
    ]
    image.write_bytes(b"")
    with monkeypatch.context() as patches:
        patches.setattr(gateway_cli, "_resolve_config", lambda args: config)
        with pytest.raises(RuntimeError, match="image is empty"):
            await operation(args)
    assert log.read_text() == ""


async def test_event_log_drains_ordered_snapshots_and_closes_after_cancellation(tmp_path, monkeypatch):
    path = tmp_path / "events.jsonl"
    entered = asyncio.Event()
    blocked = asyncio.Event()
    release = threading.Event()
    loop = asyncio.get_running_loop()
    opened = []
    original_open = Path.open

    def open_log(path, *args, **kwargs):
        handle = original_open(path, *args, **kwargs)
        opened.append(handle)
        return HeldHandle(handle, release, lambda: loop.call_soon_threadsafe(blocked.set))

    async def operation():
        async with event_log(str(path)) as record:
            message = {"sequence": 1}
            record(message)
            message["sequence"] = 99
            record({"sequence": 2})
            entered.set()
            await asyncio.Event().wait()

    with monkeypatch.context() as patches:
        patches.setattr(Path, "open", open_log)
        task = asyncio.create_task(operation())
        try:
            await asyncio.wait_for(entered.wait(), HANG_SECONDS)
            await asyncio.wait_for(blocked.wait(), HANG_SECONDS)
            task.cancel()
            for _ in range(5):
                await asyncio.sleep(0)
            assert not task.done()
            release.set()
            with pytest.raises(asyncio.CancelledError):
                await task
        finally:
            release.set()
            await asyncio.gather(task, return_exceptions=True)
    assert len(opened) == 1 and opened[0].closed
    assert [json.loads(line) for line in path.read_text().splitlines()] == [{"sequence": 1}, {"sequence": 2}]


@pytest.mark.parametrize("admitted, refused", [(512, {"sequence": 512}), (1, {"payload": "x" * (32 * 1024 * 1024)})], ids=["records", "bytes"])
async def test_event_log_rejects_overflow_and_drains_admitted_records(tmp_path, monkeypatch, admitted, refused):
    path = tmp_path / "events.jsonl"
    release = threading.Event()
    original_open = Path.open
    with monkeypatch.context() as patches:
        patches.setattr(Path, "open", lambda path, *args, **kwargs: HeldHandle(original_open(path, *args, **kwargs), release))
        with pytest.raises(EventLogError, match="512 records or 32 MiB"):
            async with event_log(str(path)) as record:
                try:
                    for sequence in range(admitted):
                        record({"sequence": sequence})
                    with pytest.raises(EventLogError):
                        record(refused)
                finally:
                    release.set()
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    assert rows == [{"sequence": sequence} for sequence in range(admitted)]


async def test_event_log_write_failure_stops_the_owner_with_an_actionable_error(tmp_path, monkeypatch):
    path = tmp_path / "events.jsonl"
    closed = []

    class FailingFile:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            closed.append(True)

        def write(self, line):
            raise OSError("fixture disk write failure")

    monkeypatch.setattr(Path, "open", lambda *args, **kwargs: FailingFile())
    with pytest.raises(EventLogError, match="Cannot write event log.*fixture disk write failure"):
        async with event_log(str(path)) as record:
            record({"sequence": 1})
            await asyncio.Event().wait()
    assert closed == [True]


async def test_upload_declares_its_length_and_hash_and_closes_a_partially_consumed_body(tmp_path, monkeypatch):
    path = tmp_path / "file.bin"
    payload = b"fixture" * 200_000
    path.write_bytes(payload)
    opened = []
    original_open = Path.open

    def open_file(path, *args, **kwargs):
        handle = original_open(path, *args, **kwargs)
        opened.append(handle)
        return handle

    class Client:
        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            pass

        async def put(self, url, *, params, headers, content):
            assert headers["Content-Length"] == str(len(payload))
            assert headers[probes.UPLOAD_LENGTH_HEADER] == str(len(payload))
            assert headers[probes.UPLOAD_SHA256_HEADER] == hashlib.sha256(payload).hexdigest()
            assert await anext(content) == payload[:1 << 20]
            return httpx.Response(400, json={"error": "fixture rejection"})

    config = GatewayConfig("127.0.0.1", 1, "synthetic", "ws")
    with monkeypatch.context() as patches:
        patches.setattr(Path, "open", open_file)
        patches.setattr(GatewayConfig, "http_client", lambda cfg, timeout: Client())
        with pytest.raises(RuntimeError, match="fixture rejection"):
            await probes._upload_file(config, path, path.name, timeout_s=1)
    assert len(opened) == 2 and all(handle.closed for handle in opened)
