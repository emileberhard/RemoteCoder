import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { resolve } from "node:path";
import { IsolatedGateway } from "./isolated-gateway.mjs";

const binary = process.argv[2];
assert(binary, "Pass the candidate gateway binary");
const gateway = await IsolatedGateway.create(resolve(binary));
try {
    await gateway.writeGatewayEnv([]);
    await gateway.start();
    const requester = await gateway.connect();
    const wav = new Uint8Array(44 + 320);
    const view = new DataView(wav.buffer);
    wav.set(Buffer.from("RIFF"), 0); view.setUint32(4, wav.length - 8, true);
    wav.set(Buffer.from("WAVEfmt "), 8); view.setUint32(16, 16, true);
    view.setUint16(20, 1, true); view.setUint16(22, 1, true); view.setUint32(24, 16000, true);
    view.setUint32(28, 32000, true); view.setUint16(32, 2, true); view.setUint16(34, 16, true);
    wav.set(Buffer.from("data"), 36); view.setUint32(40, 320, true);
    const sha256 = createHash("sha256").update(wav).digest("hex");
    const legacy = await fetch(`${gateway.base}/uploads?name=legacy.wav`, {
        method: "POST", headers: { Authorization: `Bearer ${gateway.token}`, "Content-Type": "application/octet-stream",
            "X-RemoteCoder-SHA256": sha256 }, body: wav,
    });
    assert.equal(legacy.status, 201);
    const uploadId = crypto.randomUUID();
    const part = (offset, bytes) => fetch(`${gateway.base}/uploads/${uploadId}?name=recording.wav`, {
        method: "PUT", headers: { Authorization: `Bearer ${gateway.token}`, "Content-Type": "application/octet-stream",
            "X-RemoteCoder-Upload-Offset": String(offset), "X-RemoteCoder-Upload-Length": String(wav.length),
            "X-RemoteCoder-SHA256": sha256 }, body: bytes,
    });
    const first = await part(0, wav.subarray(0, 200));
    assert.equal(first.status, 200);
    assert.deepEqual(await first.json(), { offset: 200 });
    const last = await part(200, wav.subarray(200));
    assert.equal(last.status, 201);
    const { path } = await last.json();
    const absent = await requester.rpc("dictation/transcribe", { path, durationMs: 10 });
    assert.equal(absent.error.data.reason, "noHost");
    const raw = new WebSocket(gateway.base.replace("http:", "ws:") + "/ws", { headers: { Authorization: `Bearer ${gateway.token}` } });
    const ready = new Promise(resolve => { raw.onmessage = event => {
        const message = JSON.parse(String(event.data));
        if (message.method === "daemon/ready") resolve(message.params);
    }; });
    raw.onopen = () => raw.send(JSON.stringify({ id: 1, method: "initialize", params: {
        clientInfo: { name: "dictation_probe", title: "Dictation probe", version: "1" }, capabilities: { experimentalApi: true } } }));
    assert.equal((await gateway.within(ready, 5000, "Client did not receive daemon/ready")).capabilities.dictationEveryone, true);
    raw.close();
    const host = await gateway.connect();
    const previous = host.ws.onmessage;
    let mode = "success";
    let holdStarted;
    let holdCancelled;
    host.ws.onmessage = async event => {
        previous(event);
        const message = JSON.parse(String(event.data));
        if (message.method === "dictation/host/cancel") { holdCancelled?.(message.params.operationId); return; }
        if (message.method !== "dictation/host/transcribe") return;
        if (mode === "hold") { holdStarted?.(message.params.operationId); return; }
        if (mode === "disconnect") { host.ws.close(); return; }
        const download = await fetch(`${gateway.base}/files/download`, {
            method: "POST", headers: { Authorization: `Bearer ${gateway.token}`, "Content-Type": "application/json" },
            body: JSON.stringify({ path: message.params.path }),
        });
        assert.equal(download.status, 200);
        assert.deepEqual(new Uint8Array(await download.arrayBuffer()), wav);
        const result = await host.rpc("dictation/host/result", { operationId: message.params.operationId,
            outcome: "succeeded", text: "Isolated dictation", model: "batch",
            ...(mode === "everyone" ? { everyone: "Isolated dictation and another voice" } : {}) });
        assert.equal(result.result.accepted, true);
    };
    assert(!((await host.rpc("dictation/host/declare", { serving: true })).error));
    const success = await requester.rpc("dictation/transcribe", { path, durationMs: 10 });
    assert.deepEqual(success.result, { text: "Isolated dictation", model: "batch" });
    mode = "everyone";
    assert.deepEqual((await requester.rpc("dictation/transcribe", { path, durationMs: 10 })).result,
        { text: "Isolated dictation", everyone: "Isolated dictation and another voice", model: "batch" });
    mode = "hold";
    const started = new Promise(resolve => { holdStarted = resolve; });
    const cancelled = new Promise(resolve => { holdCancelled = resolve; });
    const requestId = "dictation-cancel-probe";
    requester.ws.send(JSON.stringify({ id: requestId, method: "dictation/transcribe", params: { path, durationMs: 10 } }));
    const operationId = await gateway.within(started, 5000, "Host did not receive the cancel probe");
    requester.ws.send(JSON.stringify({ method: "$/cancelRequest", params: { id: requestId } }));
    assert.equal(await gateway.within(cancelled, 5000, "Host did not receive cancellation"), operationId);
    mode = "success";
    const declarations = new Set();
    const confirmed = new Promise(resolve => {
        host.ws.addEventListener("message", event => {
            const message = JSON.parse(String(event.data));
            if (message.id === "withdraw-probe" || message.id === "enable-probe") {
                assert(!message.error);
                declarations.add(message.id);
                if (declarations.size === 2) resolve();
            }
        });
    });
    host.ws.send(JSON.stringify({ id: "withdraw-probe", method: "dictation/host/declare", params: { serving: false } }));
    host.ws.send(JSON.stringify({ id: "enable-probe", method: "dictation/host/declare", params: { serving: true } }));
    await gateway.within(confirmed, 5000, "Ordered declarations were not acknowledged");
    assert.deepEqual((await requester.rpc("dictation/transcribe", { path, durationMs: 10 })).result,
        { text: "Isolated dictation", model: "batch" });
    mode = "disconnect";
    const lost = await requester.rpc("dictation/transcribe", { path, durationMs: 10 });
    assert.equal(lost.error.data.reason, "hostLost");
    console.log(JSON.stringify({ status: "passed", upload: true, legacyUpload: true, partialUpload: true, everyone: true, download: true, transcript: true, noHost: true, cancelled: true, orderedDeclarations: true, hostLost: true }));
} finally {
    await gateway.stop();
    await gateway.stopNativeDaemon(gateway.nativeDefault);
    await gateway.removeRoot();
}
