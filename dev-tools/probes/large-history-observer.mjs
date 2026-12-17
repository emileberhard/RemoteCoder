import assert from "node:assert/strict";
import { mkdir, readFile, readdir } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { randomUUID } from "node:crypto";
import { IsolatedGateway } from "./isolated-gateway.mjs";
import { installPackage, writeProviderConfig } from "./delegated-model.mjs";

const [binary, runtimePackage] = process.argv.slice(2);
assert(binary && isAbsolute(binary), "Pass the built gateway executable as an absolute path");
assert(runtimePackage && isAbsolute(runtimePackage), "Pass the matched Codex runtime package directory");

const probeModel = "rcjob-mock";
const probeProvider = "probe";
const marker = /RCBIG_(FILL|TOOL):([\w-]+)/;
const messageBytes = 256 * 1024;
const fillTurns = 4;
const messagesPerFill = 34;
const historyFloor = 32 * 1024 * 1024;
const observerResponseCeiling = 256 * 1024;
const historyModes = ["legacy", "paginated"];

function startModel() {
    const holds = new Map();
    const tools = new Map();
    const hold = name => {
        if (!holds.has(name)) {
            let release;
            holds.set(name, { arrived: false, promise: new Promise(resolve => { release = resolve; }), release });
        }
        return holds.get(name);
    };
    const tool = name => {
        if (!tools.has(name)) tools.set(name, { callId: `call_${randomUUID()}`, emitted: 0, followUps: [], offered: false });
        return tools.get(name);
    };
    const frame = event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`;
    const message = (text, phase = "final_answer") => ({ type: "response.output_item.done", item: {
        type: "message", role: "assistant", id: `msg_${randomUUID()}`, phase,
        content: [{ type: "output_text", text }] } });
    const server = Bun.serve({
        hostname: "127.0.0.1", port: 0, idleTimeout: 0,
        async fetch(request) {
            const path = new URL(request.url).pathname;
            if (request.method === "GET" && path.endsWith("/models")) {
                return Response.json({ data: [{ id: probeModel, capabilities: { endpoints: ["/v1/responses"],
                    streaming: true, tool_calls: true, prompt_tokens: 1_000_000_000, reasoning_efforts: ["medium"],
                    input_modalities: ["text"] } }] });
            }
            if (request.method !== "POST" || !path.endsWith("/responses")) return new Response("", { status: 404 });
            const body = await request.json();
            const input = body.input ?? [];
            const lastUser = input.findLastIndex(item => item.role === "user");
            const [, kind, name] = input.filter(item => item.role === "user").reverse()
                .map(item => (item.content ?? []).map(part => part.text ?? "").join("\n").match(marker))
                .find(Boolean) ?? [];
            const after = input.slice(lastUser + 1);
            const id = `resp_${randomUUID()}`;
            const head = frame({ type: "response.created", response: { id } });
            const done = frame({ type: "response.completed", response: { id, usage: { input_tokens: 1,
                input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } });
            const headers = { "Content-Type": "text/event-stream" };
            if (kind === "FILL") {
                const filler = "x".repeat(messageBytes);
                const items = Array.from({ length: messagesPerFill }, (_, n) =>
                    frame(message(`${name}-${n} ${filler}`, n === messagesPerFill - 1 ? "final_answer" : "commentary")));
                return new Response(head + items.join("") + done, { headers });
            }
            if (kind === "TOOL") {
                const state = tool(name);
                if (after.some(item => item.type === "function_call_output")) {
                    state.followUps.push(after.filter(item => item.type === "function_call_output"
                        && item.call_id === state.callId).length);
                    return new Response(head + frame(message(`RCBIG_DONE:${name}`)) + done, { headers });
                }
                const offered = JSON.stringify(body.tools ?? []);
                state.offered = offered.includes("remotecoder") && offered.includes("publish_visual");
                const gate = hold(name);
                gate.arrived = true;
                return new Response(new ReadableStream({
                    async start(controller) {
                        controller.enqueue(head);
                        await gate.promise;
                        if (request.signal.aborted) return;
                        state.emitted += 1;
                        controller.enqueue(frame({ type: "response.output_item.done", item: {
                            type: "function_call", call_id: state.callId, namespace: "remotecoder", name: "publish_visual",
                            arguments: JSON.stringify({ title: `Large history ${name}`,
                                html: `<main><h1>Large history ${name}</h1></main>` }) } }) + done);
                        controller.close();
                    },
                }), { headers });
            }
            return new Response(head + frame(message("ack")) + done, { headers });
        },
    });
    return { server, tool, held: name => holds.get(name)?.arrived === true, release: name => hold(name).release() };
}

const ok = (reply, what) => {
    assert(!reply.error, `${what} failed: ${JSON.stringify(reply.error)}`);
    return reply.result;
};

async function journal(lab, threadId) {
    const path = lab.path(process.platform === "darwin" ? "Library/Logs/remote-coder/journal"
        : ".local/state/remote-coder/logs/journal");
    const records = [];
    for (const name of await readdir(path).catch(() => [])) {
        for (const line of (await readFile(join(path, name), "utf8")).split("\n")) {
            if (!line.includes(threadId)) continue;
            records.push(JSON.parse(line));
        }
    }
    return records;
}

async function latestTurn(client, threadId) {
    const page = ok(await client.rpc("thread/turns/list",
        { threadId, limit: 1, sortDirection: "desc", itemsView: "notLoaded" }), "thread/turns/list");
    return page.data[0];
}

async function settledTurn(lab, client, threadId, turnId) {
    return lab.waitFor(async () => {
        const turn = await latestTurn(client, threadId);
        return turn?.id === turnId && turn.status !== "inProgress" ? turn : null;
    }, 300);
}

async function historyBytes(client, threadId) {
    let bytes = 0;
    let cursor = null;
    do {
        const page = ok(await client.rpc("thread/items/list", { threadId, limit: 4, sortDirection: "asc", cursor }),
            "thread/items/list");
        for (const entry of page.data) bytes += JSON.stringify(entry.item).length;
        cursor = page.nextCursor;
    } while (cursor);
    return bytes;
}

async function fullRead(lab, threadId) {
    const client = await lab.connect();
    try {
        const reply = await client.rpc("thread/read", { threadId, includeTurns: true });
        assert(reply.error, "A full thread/read of the synthetic history unexpectedly fit one response");
        return { code: reply.error.code, kind: reply.error.data?.kind ?? null };
    } catch (error) {
        assert.match(error.message, /closed/, `Full thread/read failed unexpectedly: ${error.message}`);
        return { closed: true };
    } finally {
        client.ws.close();
    }
}

async function newestSummary(client, threadId, turnId) {
    const started = performance.now();
    const page = ok(await client.rpc("thread/turns/list",
        { threadId, limit: 1, sortDirection: "desc", itemsView: "summary" }), "newest turn summary").data;
    const elapsedMs = Math.round(performance.now() - started);
    assert.equal(page.length, 1, "The newest turn summary is not exactly one turn");
    assert.equal(page[0].id, turnId, "The newest turn summary names another turn");
    const items = page[0].items;
    assert(items.every(item => item.type === "userMessage" || item.type === "agentMessage"),
        `The newest turn summary carried ${items.map(item => item.type).join(", ")}`);
    return { items, elapsedMs };
}

async function runningEvidence(client, threadId, turnId, clientId) {
    const thread = ok(await client.rpc("thread/read", { threadId, includeTurns: false }), "thread/read").thread;
    assert.equal(thread.status.type, "active", "The held turn's thread/read status is not active");
    const page = ok(await client.rpc("thread/turns/list",
        { threadId, limit: 20, sortDirection: "desc", itemsView: "notLoaded" }), "newest turns").data;
    const running = page.filter(turn => turn.status === "inProgress").map(turn => turn.id);
    assert.deepEqual(running, [turnId], "The newest turn page does not show exactly the held turn running");
    const summary = await newestSummary(client, threadId, turnId);
    assert(summary.items.some(item => item.type === "userMessage" && item.clientId === clientId),
        "The running turn's summary lacks its user message clientId");
    return { threadStatus: thread.status.type, turnRows: page.length, running: running.length,
        summaryItems: summary.items.length, summaryMs: summary.elapsedMs };
}

async function journey(lab, model, historyMode) {
    const owner = await lab.connect();
    const started = ok(await owner.rpc("thread/start", { cwd: lab.path("work"), model: probeModel,
        modelProvider: probeProvider, historyMode }), "thread/start");
    const threadId = started.thread.id;
    for (let n = 0; n < fillTurns; n++) {
        const turn = ok(await owner.rpc("turn/start", { threadId, clientUserMessageId: randomUUID(),
            input: [{ type: "text", text: `RCBIG_FILL:${historyMode}-${n}`, text_elements: [] }] }), "fill turn/start");
        assert.equal((await settledTurn(lab, owner, threadId, turn.turn.id)).status, "completed");
    }
    const bytes = await historyBytes(owner, threadId);
    assert(bytes > historyFloor, `Synthetic history is only ${bytes} bytes`);
    const full = await fullRead(lab, threadId);

    const toolClientId = randomUUID();
    const toolTurn = ok(await owner.rpc("turn/start", { threadId, clientUserMessageId: toolClientId,
        input: [{ type: "text", text: `RCBIG_TOOL:${historyMode}`, text_elements: [] }] }), "tool turn/start");
    const turnId = toolTurn.turn.id;
    await lab.waitFor(() => model.held(historyMode), 120);
    assert(model.tool(historyMode).offered, "The RemoteCoder publish_visual tool was not offered to the model");
    const pendingEvidence = await runningEvidence(owner, threadId, turnId, toolClientId);
    owner.ws.close();
    const subscribed = await lab.waitFor(async () => (await journal(lab, threadId))
        .find(record => record.event === "observer_resume" && record.turnId === turnId), 120);
    assert.equal(subscribed.threadStatus, "active");
    model.release(historyMode);

    const reader = await lab.connect();
    try {
        const ended = await settledTurn(lab, reader, threadId, turnId);
        assert.equal(ended.status, "completed", "The observed turn did not complete exactly");
        await lab.waitFor(async () => {
            const active = ok(await reader.rpc("daemon/activeTurns", {}), "daemon/activeTurns");
            return active.coverage?.codex === true && !active.activeTurns.some(turn => turn.threadId === threadId);
        }, 120);
        const records = await journal(lab, threadId);
        const dispatches = records.filter(record => record.event === "dispatch" && record.turnId === turnId);
        assert.equal(dispatches.length, 1, `Expected one registry dispatch, saw ${dispatches.length}`);
        assert.equal(dispatches[0].tool, "publish_visual");
        assert.equal(dispatches[0].outcome, "ok");
        const resumes = records.filter(record => record.event === "observer_resume");
        assert(resumes.length > 0, "No observer resume was journalled");
        for (const resume of resumes) {
            assert(resume.responseBytes < observerResponseCeiling,
                `Observer resume transferred ${resume.responseBytes} bytes`);
            assert(resume.turnRows <= 21, `Observer resume listed ${resume.turnRows} turns`);
        }
        const items = ok(await reader.rpc("thread/items/list",
            { threadId, turnId, limit: 50, sortDirection: "asc" }), "turn items").data.map(entry => entry.item);
        const toolItems = items.filter(item => item.type === "dynamicToolCall");
        if (historyMode === "paginated") {
            assert.equal(toolItems.length, 1, `Expected one canonical tool item, saw ${toolItems.length}`);
        } else {
            assert(toolItems.length <= 1, `Expected at most one canonical tool item, saw ${toolItems.length}`);
        }
        const finalSummary = await newestSummary(reader, threadId, turnId);
        const finalMessage = finalSummary.items.findLast(item => item.type === "agentMessage");
        assert.equal(finalMessage?.text, `RCBIG_DONE:${historyMode}`, "The completed turn's summary lacks its final message");
        assert(finalMessage.phase == null || finalMessage.phase === "final_answer",
            `The completed turn's summary message has phase ${finalMessage.phase}`);
        const call = model.tool(historyMode);
        assert.equal(call.emitted, 1, "The model emitted the tool call more than once");
        assert.equal(call.followUps.at(-1), 1, "The final model request did not carry exactly one tool result");
        return { historyMode, threadId, turnId, historyBytes: bytes, fullRead: full, pendingEvidence, status: ended.status,
            dispatches: dispatches.length, toolItems: toolItems.length, modelFollowUps: call.followUps,
            finalSummary: { items: finalSummary.items.map(item => item.type), phase: finalMessage.phase ?? null,
                elapsedMs: finalSummary.elapsedMs },
            observerResumes: resumes.map(({ threadStatus, turnRows, responseBytes, lookup, finished, adoptedTurnId }) =>
                ({ threadStatus, turnRows, responseBytes, lookup, finished, adoptedTurnId })) };
    } finally {
        reader.ws.close();
    }
}

async function codexServes(lab) {
    const client = await lab.connect();
    try {
        return !(await client.rpc("thread/list", { limit: 1 })).error;
    } finally {
        client.ws.close();
    }
}

const model = startModel();
const lab = await IsolatedGateway.create(binary);
let failure;
try {
    await mkdir(lab.path("work"), { recursive: true });
    await installPackage(lab, runtimePackage);
    await writeProviderConfig(lab, model);
    await lab.writeGatewayEnv([`RC_CODEX_GATEWAY_EXTERNAL_PROVIDERS_FILE=${lab.path("external-providers.json")}`]);
    await lab.start();
    await lab.waitFor(() => codexServes(lab), 120);
    const receipt = [];
    for (const historyMode of historyModes) receipt.push(await journey(lab, model, historyMode));
    console.log(JSON.stringify(receipt, null, 1));
} catch (error) {
    failure = error;
} finally {
    await lab.stop().catch(() => lab.forceStop());
    if (await lab.hasNativeDaemon(lab.path(".codex"))) await lab.stopNativeDaemon(lab.path(".codex"));
    model.server.stop(true);
    lab.router?.stop(true);
    if (failure) {
        console.error(`Large-history observer acceptance failed; evidence retained at ${lab.root}`);
        throw failure;
    }
    await lab.removeRoot();
}
