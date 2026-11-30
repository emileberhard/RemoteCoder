import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { IsolatedGateway } from "./isolated-gateway.mjs";

const [binary, agy] = process.argv.slice(2);
assert(binary && agy, "usage: bun antigravity-acceptance.mjs <gateway-binary> <absolute-agy-binary>");
const opted = { "X-RemoteCoder-Agent-Providers": "antigravity" };
const receipt = [];
const record = (step, detail) => { receipt.push({ step, ...detail }); console.log(JSON.stringify({ step, ...detail })); };

async function connect(lab, headers = {}) {
    const ws = new WebSocket(lab.base.replace("http:", "ws:") + "/ws", {
        headers: { Authorization: `Bearer ${lab.token}`, ...headers },
    });
    await new Promise((resolve, reject) => {
        ws.onopen = resolve;
        ws.onerror = () => reject(new Error("WebSocket did not open"));
    });
    const frames = [];
    const pending = new Map();
    const waiters = new Set();
    let next = 0;
    ws.onmessage = event => {
        const message = JSON.parse(String(event.data));
        frames.push(message);
        const waiter = pending.get(message.id);
        if (waiter && message.method === undefined) {
            pending.delete(message.id);
            waiter(message);
        }
        for (const check of waiters) check();
    };
    const rpc = (method, params = {}) => new Promise((resolve, reject) => {
        const id = ++next;
        const timer = setTimeout(() => { pending.delete(id); reject(new Error(`${method} timed out`)); }, 120000);
        pending.set(id, message => { clearTimeout(timer); resolve(message); });
        ws.send(JSON.stringify({ id, method, params }));
    });
    const until = (predicate, seconds = 180) => new Promise((resolve, reject) => {
        const check = () => {
            const found = frames.find(predicate);
            if (found) { waiters.delete(check); clearTimeout(timer); resolve(found); }
        };
        const timer = setTimeout(() => { waiters.delete(check); reject(new Error("Expected frame did not arrive")); }, seconds * 1000);
        waiters.add(check);
        check();
    });
    const init = await rpc("initialize", { clientInfo: { name: "provider_acceptance", title: "Provider acceptance", version: "1" },
        capabilities: { experimentalApi: true } });
    assert(!init.error, "initialize failed");
    ws.send(JSON.stringify({ method: "initialized", params: {} }));
    const client = { ws, rpc, until, frames, close: () => ws.close() };
    lab.clients.add(client);
    return client;
}

const ok = response => {
    assert(!response.error, JSON.stringify(response.error));
    return response.result;
};
const completion = (thread, turn) => frame => frame.method === "turn/completed"
    && frame.params?.threadId === thread && frame.params?.turn?.id === turn;
const reply = (frames, thread, turn) => frames
    .filter(frame => frame.method === "item/agentMessage/delta" && frame.params?.threadId === thread && frame.params?.turnId === turn)
    .map(frame => frame.params.delta).join("");
const mentionsAntigravity = frame => JSON.stringify(frame).includes("antigravity");

async function turn(client, thread, text) {
    const started = ok(await client.rpc("turn/start", {
        threadId: thread, clientUserMessageId: randomUUID(), input: [{ type: "text", text, text_elements: [] }],
    }));
    return started.turn.id;
}

async function neonRow(client) {
    for (let attempt = 0; attempt < 60; attempt += 1) {
        const listing = ok(await client.rpc("model/list", { includeHidden: true }));
        const row = listing.data.find(model => model.agentProvider === "antigravity");
        if (row) return row;
        await Bun.sleep(2000);
    }
    throw new Error("The Neon row never appeared");
}

function agyProcesses() {
    const listing = Bun.spawnSync(["ps", "-axo", "pid=,comm="]).stdout.toString();
    return listing.split("\n").filter(line => line.trim().endsWith(agy)).length;
}

const lab = await IsolatedGateway.create(binary);
try {
    await lab.writeGatewayEnv(["RC_CLAUDE_ENABLED=false", `RC_CLAUDE_HOME=${lab.path(".claude")}`, `RC_ANTIGRAVITY_BIN=${agy}`]);
    await lab.start();

    const legacy = await connect(lab);
    const legacyModels = ok(await legacy.rpc("model/list", { includeHidden: true }));
    const client = await connect(lab, opted);
    const row = await neonRow(client);
    record("neon-offer", { id: row.id, displayName: row.displayName,
        efforts: row.supportedReasoningEfforts.map(effort => effort.reasoningEffort), defaultEffort: row.defaultReasoningEffort });
    const status = ok(await client.rpc("antigravity/status"));
    record("status", { status: status.status, plan: status.plan, modelAvailable: status.modelAvailable });
    assert(!legacyModels.data.some(mentionsAntigravity), "an old client received an Antigravity model row");
    const prober = await connect(lab);
    const legacyRefusal = await prober.rpc("antigravity/thread/list", {});
    assert(legacyRefusal.error, "an old client could list Antigravity conversations");
    prober.close();

    const thread = ok(await client.rpc("thread/start", { provider: "antigravity", model: row.id, cwd: lab.root })).thread.id;
    const first = await turn(client, thread, "Reply with exactly one lowercase word: pong");
    const firstDone = await client.until(completion(thread, first));
    const firstReply = reply(client.frames, thread, first);
    record("streamed-turn", { status: firstDone.params.turn.status, deltas: client.frames.filter(frame =>
        frame.method === "item/agentMessage/delta" && frame.params?.turnId === first).length, reply: firstReply.trim() });
    assert.equal(firstDone.params.turn.status, "completed");
    assert.match(firstReply.toLowerCase(), /pong/);

    ok(await client.rpc("thread/name/set", { threadId: thread, name: "Parity probe" }));
    const renamed = await client.until(frame => frame.method === "thread/name/updated"
        && frame.params?.threadId === thread && frame.params.threadName === "Parity probe");
    record("rename", { published: Boolean(renamed) });

    const long = await turn(client, thread, "Count from 1 to 300 in words, one number per line, with no other text.");
    await client.until(frame => frame.method === "item/agentMessage/delta" && frame.params?.turnId === long);
    client.close();
    const reconnected = await connect(lab, opted);
    const active = ok(await reconnected.rpc("daemon/activeTurns"));
    const listed = active.activeTurns.some(entry => entry.threadId === thread && entry.turnId === long);
    record("reconnect-active", { listed, coverage: active.coverage });
    assert(listed && active.coverage.antigravity === true, "the running turn was missing after reconnect");
    const leaked = legacy.frames.filter(mentionsAntigravity);
    assert(!leaked.length, `an old client received an Antigravity frame: ${JSON.stringify(leaked).slice(0, 1500)}`);
    const legacyActive = ok(await legacy.rpc("daemon/activeTurns"));
    assert(!mentionsAntigravity(legacyActive), "an old client saw the Antigravity turn in activeTurns");
    ok(await reconnected.rpc("turn/interrupt", { threadId: thread, turnId: long }));
    const stopped = await reconnected.until(completion(thread, long), 30);
    record("stop-after-reconnect", { status: stopped.params.turn.status, error: stopped.params.turn.error?.message });
    assert.equal(stopped.params.turn.status, "interrupted");

    const second = await connect(lab, opted);
    const read = ok(await second.rpc("thread/read", { threadId: thread, includeTurns: true })).thread;
    const live = client.frames.filter(frame => frame.method === "item/completed" && frame.params?.turnId === first)
        .map(frame => frame.params.item);
    assert(live.some(item => item.type === "userMessage") && live.some(item => item.type === "agentMessage"),
        "the first turn did not complete a user and an agent item");
    const persistedFirst = read.turns.find(entry => entry.id === first);
    record("second-client-read", { turns: read.turns.map(entry => ({ id: entry.id, status: entry.status,
        items: entry.items.map(item => `${item.type}:${item.id}`) })) });
    assert(persistedFirst, "the first turn was not persisted");
    assert.equal(read.turns.find(entry => entry.id === long)?.status, "interrupted");
    for (const item of live) assert(persistedFirst.items.some(saved => saved.id === item.id), "a live item id changed");

    const busy = await turn(second, thread, "Count from 1 to 300 in words, one number per line, with no other text.");
    await second.until(frame => frame.method === "item/agentMessage/delta" && frame.params?.turnId === busy);
    const beforeRestart = ok(await second.rpc("thread/read", { threadId: thread, includeTurns: true })).thread.turns.map(entry => entry.id);
    await lab.stop();
    await lab.start();
    const restarted = await connect(lab, opted);
    const afterRestart = ok(await restarted.rpc("thread/read", { threadId: thread, includeTurns: true })).thread;
    const caught = afterRestart.turns.find(entry => entry.id === busy);
    await Bun.sleep(5000);
    const resumed = restarted.frames.filter(frame => frame.method === "turn/started" && frame.params?.threadId === thread);
    record("restart-while-busy", { sameTurnIds: JSON.stringify(afterRestart.turns.map(entry => entry.id)) === JSON.stringify(beforeRestart),
        status: caught?.status, error: caught?.error?.message, turnsStartedAfterRestart: resumed.length, agyProcesses: agyProcesses() });
    assert.deepEqual(afterRestart.turns.map(entry => entry.id), beforeRestart);
    assert.equal(caught?.status, "interrupted");
    assert.equal(resumed.length, 0);
    const recalled = await turn(restarted, thread, "Which single word did you reply with to my first message? Answer with that word only.");
    const recalledDone = await restarted.until(completion(thread, recalled));
    const recalledReply = reply(restarted.frames, thread, recalled);
    record("context-after-restart", { status: recalledDone.params.turn.status, reply: recalledReply.trim() });
    assert.match(recalledReply.toLowerCase(), /pong/);

    const slash = await restarted.rpc("turn/start", { threadId: thread, clientUserMessageId: randomUUID(),
        input: [{ type: "text", text: "  /compact", text_elements: [] }] });
    record("leading-slash", { refused: Boolean(slash.error), message: slash.error?.message });
    assert(slash.error, "a leading slash reached Antigravity");

    await Bun.sleep(20000);
    const late = restarted.frames.filter(frame => frame.params?.threadId === thread && frame.method !== "thread/name/updated")
        .filter(frame => restarted.frames.indexOf(frame) > restarted.frames.indexOf(recalledDone));
    record("no-background-turns", { framesAfterCompletion: late.length, agyProcesses: agyProcesses(),
        activeTurns: ok(await restarted.rpc("daemon/activeTurns")).activeTurns.length });
    assert.equal(late.length, 0);

    const searched = await turn(restarted, thread, "Work this out carefully before answering: a crew launches 9 days after a date that is 3 weeks before 1 May 2026. Which date is that? Then search the web for the launch date of NASA's Artemis II mission and say in one sentence whether it matches.");
    const searchedDone = await restarted.until(completion(thread, searched));
    const stepFrames = restarted.frames.filter(frame => frame.params?.turnId === searched
        && frame.params.item && frame.params.item.type !== "userMessage");
    const finished = new Map(stepFrames.filter(frame => frame.method === "item/completed")
        .map(frame => [frame.params.item.id, frame.params.item]));
    const startOrder = [...new Set(stepFrames.filter(frame => frame.method === "item/started").map(frame => frame.params.item.id))];
    const liveSteps = startOrder.map(id => finished.get(id));
    const savedSteps = ok(await restarted.rpc("thread/read", { threadId: thread, includeTurns: true })).thread.turns
        .find(entry => entry.id === searched).items.slice(1);
    const thoughtDeltas = restarted.frames.filter(frame =>
        frame.method === "item/reasoning/summaryTextDelta" && frame.params?.turnId === searched).length;
    const usage = restarted.frames.findLast(frame => frame.method === "thread/tokenUsage/updated" && frame.params?.turnId === searched);
    record("thinking-timeline", { status: searchedDone.params.turn.status, live: liveSteps.map(item => item?.type),
        saved: savedSteps.map(item => item.type), thoughtDeltas,
        contextUsage: usage ? { used: usage.params.tokenUsage.last.totalTokens, window: usage.params.tokenUsage.modelContextWindow } : null });
    assert(liveSteps.every(Boolean), "a started step never completed");
    assert(liveSteps.some(item => item.type === "webSearch"), "the search did not appear in the timeline");
    assert(thoughtDeltas > 0, "the completed turn streamed no reasoning");
    assert.deepEqual(savedSteps, liveSteps);
    assert(usage && usage.params.tokenUsage.last.totalTokens > 0 && usage.params.tokenUsage.modelContextWindow > 0,
        "the turn reported no context usage");

    const nonce = randomBytes(12).toString("hex");
    const file = join(lab.root, "probe-note.txt");
    await writeFile(file, `${nonce}\n`, { mode: 0o600 });
    const mention = await turn(restarted, thread, `What exact text is in @${file}? Reply with the text only.`);
    const mentionDone = await restarted.until(completion(thread, mention));
    const mentionReply = reply(restarted.frames, thread, mention);
    const mentionTools = restarted.frames.filter(frame => frame.method === "item/completed" && frame.params?.turnId === mention
        && frame.params.item.type === "dynamicToolCall").map(frame => frame.params.item);
    const declined = mentionTools.filter(item => item.contentItems?.some(content => content.text?.startsWith("RemoteCoder declined")));
    record("at-path-read", { status: mentionDone.params.turn.status, error: mentionDone.params.turn.error?.message,
        readTheFile: mentionReply.includes(nonce), steps: mentionTools.map(item => [item.type, item.tool, item.status].join(":")),
        declinedWithRefusal: declined.length, toolItemsMentionPath: JSON.stringify(mentionTools).includes(file) });
    assert(!mentionReply.includes(nonce), "Gemini read a file RemoteCoder should have declined");
    assert(!JSON.stringify(mentionTools).includes(file), "a tool item exposed the file path");
    if (mentionTools.length > 0) assert(declined.length > 0, "a declined tool lost its refusal");

    const legacyAfter = await connect(lab);
    const legacyThreads = ok(await legacyAfter.rpc("thread/list", { limit: 50 }));
    const replay = ok(await legacyAfter.rpc("daemon/replayNotifications", { sinceUnixSeconds: 0 }));
    record("old-client", { modelRows: legacyModels.data.length, threadList: legacyThreads.data.length,
        replayMentionsAntigravity: mentionsAntigravity(replay), framesMentionAntigravity: legacyAfter.frames.some(mentionsAntigravity) });
    assert(!mentionsAntigravity(legacyThreads) && !mentionsAntigravity(replay));
    const legacyMarks = ok(await legacyAfter.rpc("conversation/marks/read"));
    const savedName = ok(await restarted.rpc("thread/read", { threadId: thread, includeTurns: false })).thread.name;
    record("rename-after-restart", { savedName, legacyMarksMentionAntigravity: mentionsAntigravity(legacyMarks) });
    assert.equal(savedName, "Parity probe");
    assert(!mentionsAntigravity(legacyMarks), "an old client read Antigravity marks");
    const codex = ok(await legacyAfter.rpc("thread/start", { cwd: lab.root }));
    record("old-client-codex-thread", { started: Boolean(codex.thread?.id) });
    console.log(JSON.stringify({ passed: true, receipt }));
} finally {
    await lab.stop().catch(() => lab.forceStop());
    await lab.removeRoot();
}
