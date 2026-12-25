import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { connect } from "node:net";
import { dirname, isAbsolute, join } from "node:path";
import { IsolatedGateway } from "./isolated-gateway.mjs";
import { installPackage, writeProviderConfig } from "./delegated-model.mjs";

const [binary, runtimePackage, evidence] = process.argv.slice(2);
assert(binary && isAbsolute(binary), "Pass the built gateway executable as an absolute path");
assert(runtimePackage && isAbsolute(runtimePackage), "Pass the matched Codex runtime package directory");

const probeModel = "rcjob-mock";
const probeProvider = "probe";
const receipt = {};

function startModel() {
    const calls = new Map();
    const frame = event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`;
    const item = value => frame({ type: "response.output_item.done", item: value });
    const server = Bun.serve({
        hostname: "127.0.0.1", port: 0, idleTimeout: 0,
        async fetch(request) {
            const path = new URL(request.url).pathname;
            if (request.method === "GET" && path.endsWith("/models")) {
                return Response.json({ data: [{ id: probeModel, capabilities: { endpoints: ["/v1/responses"],
                    streaming: true, tool_calls: true, prompt_tokens: 1_000_000, reasoning_efforts: ["medium"],
                    input_modalities: ["text", "image"] } }] });
            }
            if (request.method !== "POST" || !path.endsWith("/responses")) return new Response("", { status: 404 });
            const input = (await request.json()).input ?? [];
            const [, name] = input.filter(entry => entry.role === "user").reverse()
                .map(entry => (entry.content ?? []).map(part => part.text ?? "").join("\n").match(/RCTRY:([\w-]+)/))
                .find(Boolean) ?? [];
            const call = calls.get(name);
            const output = call && input.find(entry => entry.type === "function_call_output" && entry.call_id === call.id);
            if (output) call.output = output.output;
            const id = `resp_${randomUUID()}`;
            const next = call && !output
                ? { type: "function_call", call_id: call.id, namespace: "remotecoder", name: "publish_visual",
                    arguments: JSON.stringify(call.arguments) }
                : { type: "message", role: "assistant", id: `msg_${randomUUID()}`, phase: "final_answer",
                    content: [{ type: "output_text", text: "done" }] };
            return new Response(frame({ type: "response.created", response: { id } }) + item(next)
                + frame({ type: "response.completed", response: { id, usage: { input_tokens: 1,
                    input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } }),
                { headers: { "Content-Type": "text/event-stream" } });
        },
    });
    return { server, plan: (name, args) => calls.set(name, { id: `call_${randomUUID()}`, arguments: args }),
        output: name => calls.get(name).output };
}

const ok = (reply, what) => {
    assert(!reply.error, `${what} failed: ${JSON.stringify(reply.error)}`);
    return reply.result;
};

class Live {
    constructor(lab, command, options = {}) {
        this.controller = new AbortController();
        this.opened = fetch(`${lab.base}/commands/live`, {
            method: "POST", signal: this.controller.signal,
            headers: { Authorization: `Bearer ${options.token ?? lab.token}`, "Content-Type": "application/json" },
            body: JSON.stringify({ visual: lab.visual, command, cwd: options.cwd ?? lab.root, timeoutMs: options.timeoutMs,
                finishOnDisconnect: options.finishOnDisconnect }),
        });
        this.buffer = Buffer.alloc(0);
    }

    async take(count) {
        this.reader ??= (await this.opened).body.getReader();
        while (this.buffer.length < count) {
            const { value, done } = await this.reader.read();
            assert(!done, "The live stream ended without an exit frame");
            this.buffer = this.buffer.length ? Buffer.concat([this.buffer, value]) : Buffer.from(value);
        }
        const taken = this.buffer.subarray(0, count);
        this.buffer = this.buffer.subarray(count);
        return taken;
    }

    async next() {
        const header = await this.take(5);
        const kind = header[0];
        return { kind, payload: await this.take(header.readUInt32BE(1)) };
    }

    async finish() {
        const digest = createHash("sha256");
        let bytes = 0, stderr = "", keepalives = 0;
        for (;;) {
            const { kind, payload } = await this.next();
            if (kind === 0) keepalives++;
            if (kind === 1) { digest.update(payload); bytes += payload.length; }
            if (kind === 2) stderr += payload;
            if (kind === 3) return { exitCode: payload.readInt32BE(0), bytes, sha256: digest.digest("hex"), stderr, keepalives };
            if (kind === 4) return { failure: payload.toString(), bytes, stderr, keepalives };
        }
    }
}

async function stalledReader(lab, command) {
    const { hostname, port } = new URL(lab.base);
    const body = JSON.stringify({ visual: lab.visual, command, cwd: lab.root });
    const socket = connect(Number(port), hostname);
    socket.on("error", () => {});
    socket.write(`POST /commands/live HTTP/1.1\r\nHost: ${hostname}\r\nAuthorization: Bearer ${lab.token}\r\n`
        + `Content-Type: application/json\r\nContent-Length: ${body.length}\r\n\r\n${body}`);
    await new Promise(resolve => socket.once("data", resolve));
    socket.pause();
    await Bun.sleep(1000);
    return socket;
}

const alive = pid => {
    try { process.kill(pid, 0); return true; } catch (error) { return error.code !== "ESRCH"; }
};

async function gone(pid) {
    const started = performance.now();
    while (alive(pid)) {
        assert(performance.now() - started < 10_000, `Process ${pid} outlived its live command`);
        await Bun.sleep(20);
    }
    return Math.round(performance.now() - started);
}

async function liveCommands(lab) {
    const refused = await new Live(lab, ["true"], { token: "wrong" }).opened;
    assert.equal(refused.status, 401);
    const relative = await new Live(lab, ["true"], { cwd: "work" }).opened;
    assert.equal(relative.status, 400);
    assert.match((await relative.json()).error, /absolute working directory/);

    const file = lab.path("noise.bin");
    const noise = Buffer.from(crypto.getRandomValues(new Uint8Array(60_000))).toString("base64").repeat(9);
    await writeFile(file, noise);
    const late = new Live(lab, ["sh", "-c", 'cat "$0"; printf late >&2; exit 7', file]);
    await late.opened;
    await Bun.sleep(5000);
    const complete = await late.finish();
    assert.deepEqual(complete, { exitCode: 7, bytes: noise.length, stderr: "late", keepalives: complete.keepalives,
        sha256: createHash("sha256").update(noise).digest("hex") });
    receipt.lateReader = { bytes: complete.bytes, exitCode: complete.exitCode };

    const missing = await new Live(lab, ["rc-no-such-program"]).finish();
    assert.equal(missing.exitCode, 127);
    const stdin = await new Live(lab, ["cat"]).finish();
    assert.deepEqual([stdin.exitCode, stdin.bytes], [0, 0]);
    receipt.timeLimit = await new Live(lab, ["sleep", "30"], { timeoutMs: 500 }).finish();
    assert.notEqual(receipt.timeLimit.exitCode, 0);

    const size = 96 * 1024 * 1024;
    const started = performance.now();
    const large = await new Live(lab, ["head", "-c", String(size), "/dev/zero"]).finish();
    assert.deepEqual([large.exitCode, large.bytes], [0, size]);
    receipt.large = { bytes: size, ms: Math.round(performance.now() - started) };

    const pidFile = lab.path("flood.pid");
    const flood = await stalledReader(lab, ["sh", "-c", 'echo $$ > "$0"; exec yes flood', pidFile]);
    const floodPid = Number(await readFile(pidFile, "utf8"));
    const client = await lab.connect();
    const chat = [];
    for (let read = 0; read < 10; read++) {
        const before = performance.now();
        ok(await client.rpc("thread/list", { limit: 1 }), "thread/list beside a stalled flood");
        chat.push(Math.round(performance.now() - before));
    }
    assert(Math.max(...chat) < 1500, `A stalled live command delayed chat reads: ${chat}`);
    flood.destroy();
    receipt.stalledFlood = { slowestChatReadMs: Math.max(...chat), stoppedAfterMs: await gone(floodPid) };

    const quiet = new Live(lab, ["sh", "-c", "sleep 300 & echo $!; wait"]);
    const child = Number((await quiet.next()).payload.toString());
    assert(alive(child));
    assert.equal((await quiet.next()).kind, 0);
    quiet.controller.abort();
    receipt.stop = { stoppedAfterMs: await gone(child) };

    const enrolled = await fetch(`${lab.base}/credentials/enroll`, {
        method: "POST", headers: { Authorization: `Bearer ${lab.token}`, "Content-Type": "application/json" },
        body: JSON.stringify({ installationId: "watcher", label: "Watcher" }),
    });
    const watching = new Live(lab, ["sh", "-c", "echo $$; exec sleep 300"], { token: (await enrolled.json()).token });
    const watched = Number((await watching.next()).payload.toString());
    const lost = assert.rejects(watching.finish(), /ended without an exit frame/);
    const revoke = Bun.spawn([binary, "credentials", "revoke", "watcher"],
        { env: lab.safeEnv, cwd: lab.root, stdout: "ignore", stderr: "pipe" });
    assert.equal(await revoke.exited, 0, await new Response(revoke.stderr).text());
    receipt.revoked = { stoppedAfterMs: await gone(watched) };
    await lost;
}

const page = (handler) => `<main><h1>Size</h1><input id="size" type="range" min="0" max="100" value="20" style="width:100%">
<p id="value">20</p><button id="apply">Apply</button><p id="status"></p></main><script>
size.${handler} = () => { value.textContent = size.value; };
apply.onclick = async () => {
    let text = '';
    const result = await remotecoder.run(['sh', '-c', 'echo applying; sleep 0.2; echo applied >> applied.txt; echo applied'],
        { onText: piece => { text += piece; } });
    status.textContent = text.split('\\n').at(-2) + ' ' + result.exitCode;
    await remotecoder.save({ applied: value.textContent });
};
const status = document.getElementById('status');
</script>`;
const script = `await drag('#size', [0.2, 0.5], [0.8, 0.5]);
await until(() => Number(document.querySelector('#value').textContent) > 60, 2000);
await tap('#apply');
await until(() => document.querySelector('#status').textContent === 'applied 0');`;

async function publications(lab, model) {
    const client = await lab.connect();
    const start = async sandbox => ok(await client.rpc("thread/start", { cwd: lab.path("work"), model: probeModel,
        modelProvider: probeProvider, sandbox, approvalPolicy: "never" }), "thread/start").thread.id;
    const publish = async (threadId, name, args) => {
        model.plan(name, { title: "Size", ...args });
        const { turn } = ok(await client.rpc("turn/start", { threadId, clientUserMessageId: randomUUID(),
            input: [{ type: "text", text: `RCTRY:${name}`, text_elements: [] }] }), "turn/start");
        const ended = await lab.waitFor(async () => {
            const { data } = ok(await client.rpc("thread/turns/list",
                { threadId, limit: 5, sortDirection: "desc", itemsView: "full" }), "thread/turns/list");
            return data.find(entry => entry.id === turn.id && entry.status !== "inProgress");
        }, 150);
        const result = model.output(name);
        const output = typeof result === "string" ? [{ text: result }] : result;
        const text = output.map(part => part.text ?? "").join("\n");
        const images = output.filter(part => part.type === "input_image").map(part => part.image_url);
        if (evidence) await Promise.all(images.map((image, index) =>
            writeFile(join(evidence, `${name}-${index}.jpg`), Buffer.from(image.split(",")[1], "base64"))));
        return { text, images: images.length, visual: ended.items.find(item => item.rcVisual)?.rcVisual };
    };
    const applied = async () => (await readFile(lab.path("work/applied.txt"), "utf8").catch(() => "")).split("\n").length - 1;
    const state = threadId => client.rpc("visual/state/read", { threadId, title: "Size" }).then(reply => ok(reply, "state"));

    const threadId = await start("danger-full-access");
    const limited = await start("read-only");
    const args = { title: "Command", html: "<p>Ready</p>" };
    const readOnly = await publish(limited, "read-only", args);
    const full = await publish(threadId, "full", args);
    assert(readOnly.visual && full.visual);
    const command = { command: ["true"], cwd: lab.root };
    assert.equal((await client.rpc("command/exec", command)).error?.code, -32602);
    assert.equal(ok(await client.rpc("command/exec", { ...command, source: "direct" }), "direct").exitCode, 0);
    lab.visual = { threadId, title: args.title, digest: full.visual.digest };
    await lab.request("/commands/live", "POST", { ...command, visual: { ...lab.visual, threadId: limited } }, [403]);
    await lab.request("/commands/live", "POST", { ...command, visual: {
        threadId: limited, title: args.title, digest: readOnly.visual.digest,
    } }, [403]);
    assert.equal((await new Live(lab, command.command).finish()).exitCode, 0);

    const marker = lab.path("plain");
    const release = lab.path("release");
    const plain = new Live(lab, ["sh", "-c",
        'echo started > "$0"; while ! test -e "$1"; do sleep 0.05; done; echo finished > "$0"', marker, release],
        { finishOnDisconnect: true, timeoutMs: 15000 });
    assert.equal((await plain.opened).status, 200);
    await lab.waitFor(() => Bun.file(marker).exists(), 5);
    plain.controller.abort();
    assert.equal((await new Live(lab, ["touch", release]).finish()).exitCode, 0);
    await lab.waitFor(async () => (await readFile(marker, "utf8")).trim() === "finished", 5);

    if (!existsSync(join(dirname(binary), "rc-visual-preview"))) return;

    const good = await publish(threadId, "good", { html: page("oninput"), try: script });
    assert.match(good.text, /Your try passed\./, good.text);
    assert.match(good.text, /exited 0/);
    assert(good.visual && good.images === 2, JSON.stringify(good));
    assert.equal(await applied(), 1);
    assert.equal((await state(threadId)).json, null);

    const broken = await publish(threadId, "broken", { html: page("onslide"), try: script });
    assert.match(broken.text, /^Not published, because the try failed: still false after 2000 ms/, broken.text);
    assert(!broken.visual && broken.images === 1, JSON.stringify(broken));
    const thrown = await publish(threadId, "thrown", {
        html: "<p>x</p><script>remotecoder.run(['sleep', '30']); Promise.reject(new DOMException('gone', 'AbortError'))</script>",
        try: "await new Promise(done => setTimeout(done, 1000))",
    });
    assert.match(thrown.text, /uncaught rejection: AbortError: gone/, thrown.text);
    assert.match(thrown.text, /ran sleep 30: still running at the end/, thrown.text);
    assert(!thrown.visual);

    const again = await publish(threadId, "again", { html: page("oninput") + "<!-- 2 -->" });
    assert.match(again.text, /publication 2 in this conversation/, again.text);

    const refused = await publish(limited, "refused", { html: page("oninput"), try: script });
    assert.match(refused.text, /run\(\) refused/, refused.text);
    assert(!refused.visual);
    assert.equal(await applied(), 1);
    receipt.tries = { good: good.text.split("\n").slice(-8), broken: broken.text.split("\n"), refused: refused.text.split("\n") };
}

const model = startModel();
const lab = await IsolatedGateway.create(binary);
let failure;
try {
    await mkdir(lab.path("work"), { recursive: true });
    if (evidence) await mkdir(evidence, { recursive: true });
    await installPackage(lab, runtimePackage);
    await writeProviderConfig(lab, model);
    await lab.writeGatewayEnv([`RC_CODEX_GATEWAY_EXTERNAL_PROVIDERS_FILE=${lab.path("external-providers.json")}`]);
    await lab.start();
    await lab.waitFor(async () => {
        const client = await lab.connect();
        try { return !(await client.rpc("thread/list", { limit: 1 })).error; } finally { client.ws.close(); }
    }, 120);
    await publications(lab, model);
    await liveCommands(lab);
    const interrupted = new Live(lab, ["sh", "-c", "echo $$; exec sleep 300"]);
    const pid = Number((await interrupted.next()).payload.toString());
    const ended = interrupted.finish();
    const unread = await stalledReader(lab, ["yes", "unread"]);
    const stopping = performance.now();
    await lab.stop();
    unread.destroy();
    const gatewayMs = Math.round(performance.now() - stopping);
    assert(gatewayMs < 15_000, `A client that stopped reading held the restart for ${gatewayMs} ms`);
    assert.equal((await ended).failure, "The host is restarting.");
    receipt.restart = { stoppedAfterMs: await gone(pid), gatewayMs };
    console.log(JSON.stringify(receipt, null, 1));
} catch (error) {
    failure = error;
} finally {
    await lab.stop().catch(() => lab.forceStop());
    if (await lab.hasNativeDaemon(lab.path(".codex"))) await lab.stopNativeDaemon(lab.path(".codex"));
    model.server.stop(true);
    lab.router?.stop(true);
    if (failure) {
        console.error(`Live visuals acceptance failed; evidence retained at ${lab.root}`);
        throw failure;
    }
    await lab.removeRoot();
}
