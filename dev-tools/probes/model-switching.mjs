import assert from "node:assert/strict";
import { checkWaits } from "./durable-waits.mjs";
import { Database } from "bun:sqlite";
import { mkdir, realpath } from "node:fs/promises";
import { isAbsolute } from "node:path";
import { IsolatedGateway, startStubRouter } from "./isolated-gateway.mjs";
import { installPackage, startModel, writeProviderConfig } from "./delegated-model.mjs";

const [binary, runtime, claude] = process.argv.slice(2);
assert([binary, runtime, claude].every(path => path && isAbsolute(path)), "Pass the gateway candidate, matched Codex package and Claude executable as absolute paths");
const lab = await IsolatedGateway.create(binary);
const work = lab.path("work");
const codexInputs = [];
const model = startModel(items => codexInputs.push(JSON.stringify(items)));
const messages = [];
let releaseHeld;
const heldResponse = new Promise(resolve => { releaseHeld = resolve; });
const routes = new Map();
let refuseRouteWrite = false;
const router = Bun.serve({
    hostname: "127.0.0.1", port: 0, idleTimeout: 0,
    async fetch(request) {
        const path = new URL(request.url).pathname;
        if (path === "/accounts/thread-routes") {
            if (request.method === "PUT" && !refuseRouteWrite) {
                const { thread_id, route } = await request.json();
                if (route) routes.set(thread_id, route);
                else routes.delete(thread_id);
            }
            return Response.json({ routes: Object.fromEntries(routes), claude: ["subscription"], codex: ["subscription"] });
        }
        if (path === "/v1/models") return Response.json({
            data: [{ id: "claude-sonnet-5", line: "sonnet", lifecycle: "active", created_at: "2026-01-01T00:00:00Z",
                capabilities: { effort: { supported: true, medium: { supported: true }, high: { supported: true } } } }], has_more: false,
        });
        if (path.endsWith("/count_tokens")) return Response.json({ input_tokens: 32 });
        if (!path.endsWith("/messages")) return new Response("", { status: 404 });
        const body = await request.json();
        messages.push(JSON.stringify(body.messages));
        if (messages.at(-1).includes("synthetic-hold")) await heldResponse;
        const usage = { input_tokens: 32, output_tokens: 2, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 };
        const message = { type: "message", id: "msg_" + crypto.randomUUID(), role: "assistant", content: [], model: body.model,
            stop_reason: null, stop_sequence: null, usage };
        const text = "synthetic-claude-reply";
        if (!body.stream) return Response.json({ ...message, content: [{ type: "text", text }], stop_reason: "end_turn" });
        const events = [
            { type: "message_start", message },
            { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } },
            { type: "content_block_delta", index: 0, delta: { type: "text_delta", text } },
            { type: "content_block_stop", index: 0 },
            { type: "message_delta", delta: { stop_reason: "end_turn", stop_sequence: null }, usage },
            { type: "message_stop" },
        ];
        return new Response(events.map(event => "event: " + event.type + "\ndata: " + JSON.stringify(event) + "\n\n").join(""),
            { headers: { "content-type": "text/event-stream" } });
    },
});

async function observer() {
    const client = await lab.connect();
    const events = [];
    client.ws.addEventListener("message", event => {
        const message = JSON.parse(String(event.data));
        if (message.method) events.push(message);
    });
    async function call(method, params = {}) {
        const response = await client.rpc(method, params);
        assert(!response.error, method + " failed: " + JSON.stringify(response.error));
        return response.result;
    }
    return { events, call, close: () => client.ws.close() };
}

const input = text => [{ type: "text", text, text_elements: [] }];
async function seed(client) {
    const { thread } = await client.call("thread/start", { provider: "claude", model: "sonnet", cwd: work });
    const threadId = thread.id;
    await client.call("conversation/subscriptions/set", { threadIds: [threadId] });
    const { turn } = await client.call("turn/start", { threadId, input: input("synthetic-opening"), model: "sonnet",
        effort: "medium", cwd: work, clientUserMessageId: crypto.randomUUID() });
    const done = await lab.waitFor(() => client.events.find(e => e.method === "turn/completed" && e.params.turn.id === turn.id), 35);
    assert.equal(done.params.turn.status, "completed", JSON.stringify(done.params.turn.error));
    assert(messages.some(body => body.includes("synthetic-opening")));
    return threadId;
}

async function subscribe(client, threadId, cursors = []) {
    const { subscriptions } = await client.call("conversation/subscriptions/set", { threadIds: [threadId], cursors });
    assert.equal(subscriptions.length, 1);
    const [cursor] = subscriptions;
    assert.equal(cursor.threadId, threadId);
    assert(Number.isSafeInteger(cursor.watermark) && cursor.epoch);
    return { threadId, epoch: cursor.epoch, afterSequence: cursor.watermark };
}

async function change(client, header, provider, name, effort = "medium", route = null) {
    const outstanding = [model.requests.length, messages.length];
    const params = {
        threadId: header.threadId, requestId: crypto.randomUUID(), expectedRevision: header.revision,
        selection: { provider, model: name, effort, route, serviceTier: null, summary: null },
    };
    const saved = await client.call("conversation/settings/update", params);
    assert.equal(saved.status, "saved");
    assert.equal(saved.conversation.revision, header.revision + 1);
    assert.equal(saved.conversation.selection.provider, provider);
    assert.equal(saved.conversation.observationMode, "gateway");
    assert(saved.conversation.switched);
    const retry = await client.call("conversation/settings/update", params);
    assert.equal(retry.conversation.revision, saved.conversation.revision);
    const stale = await client.call("conversation/settings/update", { ...params, requestId: crypto.randomUUID() });
    assert.equal(stale.status, "conflict");
    assert.deepEqual([model.requests.length, messages.length], outstanding);
    return saved.conversation;
}

function lifecycle(events, threadId, turnId) {
    return events.filter(e => ["turn/started", "turn/completed"].includes(e.method)
        && e.params?.threadId === threadId && e.params.turn.id === turnId).map(e => e.method);
}

async function confirmed(client, threadId, inputId, expected) {
    const receipt = await lab.waitFor(async () => {
        const status = await client.call("conversation/input/read", { threadId, inputId });
        return !["claimed", "sending"].includes(status.disposition) && status;
    }, 40);
    assert.equal(receipt.threadId, threadId);
    assert.equal(receipt.inputId, inputId);
    assert.equal(receipt.disposition, expected, JSON.stringify(receipt));
    assert(receipt.turnId);
    return receipt;
}

async function complete(client, params) {
    const { inputId } = params;
    const { threadId } = await client.call("conversation/resolve", { threadId: params.threadId });
    const first = await client.call("conversation/input/submit", params);
    assert.equal(first.inputId, inputId);
    assert.equal(first.threadId, threadId);
    assert(["claimed", "accepted", "sending"].includes(first.disposition), JSON.stringify(first));
    const accepted = await confirmed(client, threadId, inputId, "accepted");
    const turnId = accepted.turnId;
    const done = await lab.waitFor(() => client.events.find(e => e.method === "turn/completed"
        && e.params?.threadId === threadId && e.params.turn.id === turnId), 45);
    assert.equal(done.params.turn.status, "completed", JSON.stringify(done.params.turn.error));
    const counts = [model.requests.length, messages.length];
    const retry = await client.call("conversation/input/submit", params);
    assert.equal(retry.turnId, turnId);
    assert.deepEqual([model.requests.length, messages.length], counts);
    const exact = await client.call("turn/inspect", { threadId, turnId });
    assert.equal(exact.turnId, turnId);
    assert.equal(exact.threadId, threadId);
    return turnId;
}

async function busySwitch(live, peer, header, alias) {
    const { threadId, revision } = header;
    const run = text => {
        const inputId = crypto.randomUUID();
        return {
            threadId, inputId, input: input(text), ifActive: "queue",
            automation: { id: "synthetic-busy", runId: inputId }, constraints: { access: "full-access", cwd: work },
        };
    };
    const held = run("synthetic-hold");
    const waiting = run("synthetic-waiting");
    let turnId;
    try {
        const started = await live.call("conversation/input/submit", held);
        assert(["claimed", "accepted", "sending"].includes(started.disposition), JSON.stringify(started));
        await lab.waitFor(() => messages.some(body => body.includes("synthetic-hold")), 35);
        const receipt = await confirmed(live, threadId, held.inputId, "accepted");
        turnId = receipt.turnId;
        assert.equal(receipt.revision, revision);
        const pending = await peer.call("conversation/input/submit", waiting);
        assert.equal(pending.disposition, "wait");
        assert.deepEqual((await peer.call("thread/queue/list", { threadId })).data, []);
        const queued = { threadId: alias, clientUserMessageId: crypto.randomUUID(), input: input("synthetic-remove") };
        await peer.call("thread/queue/add", queued);
        await peer.call("thread/queue/add", queued);
        const queue = await live.call("thread/queue/list", { threadId });
        assert.deepEqual(queue.data.map(row => row.clientUserMessageId), [queued.clientUserMessageId]);
        assert((await live.call("thread/queue/delete", { threadId, queuedSubmissionId: queued.clientUserMessageId })).deleted);
        for (const name of ["first", "second"]) {
            await peer.call("thread/queue/add", { threadId: alias, clientUserMessageId: crypto.randomUUID(),
                input: input("RCJOB_ECHO:" + name) });
        }
        assert.equal((await live.call("thread/queue/list", { threadId })).data.length, 2);
        const next = await change(peer, header, "codex", "rcjob-mock");
        const active = await live.call("conversation/resolve", { threadId });
        assert.equal(active.revision, next.revision);
        assert.equal(active.active?.turnId, turnId);
        assert.equal(active.active?.provider, "claude");
        assert.equal(active.active.model, header.selection.model);
        assert.equal(active.active.effort, header.selection.effort);
        assert.equal(active.selection.provider, "codex");
        const incompatible = { ...run("synthetic-denied"), ifActive: "steer", expectedTurnId: turnId,
            constraints: { access: "read-only", cwd: work } };
        assert.equal((await peer.call("conversation/input/submit", incompatible)).disposition, "blocked");
        const steer = { ...run("synthetic-steer"), ifActive: "steer", expectedTurnId: turnId };
        const steering = await peer.call("conversation/input/submit", steer);
        assert(["claimed", "sending", "delivered"].includes(steering.disposition), JSON.stringify(steering));
        const steered = await confirmed(peer, threadId, steer.inputId, "delivered");
        assert.equal(steered.turnId, turnId);
        assert.equal((await peer.call("conversation/input/submit", steer)).turnId, turnId);
        assert.equal((await peer.call("conversation/input/submit", { ...steer, input: input("different") })).disposition, "conflict");
    } finally {
        releaseHeld();
    }
    await lab.waitFor(() => lifecycle(live.events, threadId, turnId).includes("turn/completed"), 45);
    await lab.waitFor(async () => !(await live.call("conversation/resolve", { threadId })).active, 20);
    await lab.waitFor(async () => model.requests.length >= 3 &&
        !(await live.call("thread/queue/list", { threadId })).data.length &&
        !(await live.call("conversation/resolve", { threadId })).active, 50);
    const drained = model.requests.slice(1).map(request => request.name);
    assert.deepEqual(drained, ["first", "second"]);
    assert(codexInputs[1].includes("synthetic-hold"), "Codex missed the intervening Claude turn");
    assert(codexInputs[1].includes("synthetic-steer"), "Codex missed the accepted steer");
    assert(codexInputs[1].split("synthetic-opening").length <= 2, "Codex received duplicate opening context");
    const count = model.requests.length;
    const queuedTurn = await complete(live, waiting);
    assert.notEqual(queuedTurn, turnId);
    assert.equal(model.requests.length, count + 1);
    assert(![...messages, ...codexInputs].some(body => body.includes("synthetic-denied") || body.includes("synthetic-remove")));
    return { drained, steered: turnId, waiting: queuedTurn, stalePayload: "conflict", readOnlySteer: "blocked" };
}

async function checkScopedAccess(client, threadId, rollout) {
    const policies = [];
    for (const access of ["read-only", "full-access"]) {
        const inputId = crypto.randomUUID();
        const turnId = await complete(client, {
            threadId, inputId, input: input("RCJOB_ECHO:access-" + access), ifActive: "queue",
            automation: { id: "synthetic-policy", runId: inputId }, constraints: { access, cwd: work },
        });
        const context = await lab.waitFor(async () => {
            const lines = (await Bun.file(rollout).text()).split("\n");
            lines.pop();
            return lines.map(line => JSON.parse(line)).findLast(row =>
                row.type === "turn_context" && row.payload.turn_id === turnId)?.payload;
        }, 12);
        policies.push(context.sandbox_policy.type);
        assert.equal(context.approval_policy, "never");
    }
    assert.deepEqual(policies, ["read-only", "danger-full-access"]);
    return policies;
}

function checkItemEvents(events, threadId, turnId) {
    const items = events.filter(e => ["item/started", "item/completed"].includes(e.method)
        && e.params.threadId === threadId && e.params.turnId === turnId);
    assert(items.length > 0);
    assert(items.every(e => !("startedAtOrdinal" in e.params)));
}

async function checkHistory(client, threadId, expected, sortDirection, turnId) {
    const pages = async (direction, start) => {
        const read = [];
        let cursor = start;
        do {
            const page = await client.call("thread/items/list", { threadId, turnId, sortDirection: direction, limit: 2, cursor });
            assert(page.data.every(item => !("startedAtOrdinal" in item)));
            read.push(page);
            assert(read.length < 50);
            assert(!page.nextCursor || page.nextCursor !== cursor);
            cursor = page.nextCursor;
        } while (cursor);
        return read;
    };
    const forward = await pages(sortDirection);
    const data = forward.flatMap(page => page.data);
    const turns = data.map(item => item.turnId);
    assert.deepEqual(turns.filter((id, i) => id !== turns[i - 1]), expected);
    const ids = data.map(entry => entry.item.id);
    let seen = 0;
    let oneWay = 0;
    for (const page of forward) {
        const start = seen;
        seen += page.data.length;
        if (!page.backwardsCursor) {
            oneWay += 1;
            continue;
        }
        const back = (await pages(sortDirection === "asc" ? "desc" : "asc", page.backwardsCursor))
            .flatMap(page => page.data.map(entry => entry.item.id)).reverse();
        assert([ids.slice(0, start), ids.slice(0, start + 1)].some(read => JSON.stringify(read) === JSON.stringify(back)),
            `Reading back from item ${start} returned ${back.length} items`);
    }
    assert(oneWay <= 1, `${oneWay} of ${forward.length} pages cannot be read the other way`);
}

async function codexOrigin() {
    const first = await observer();
    const second = await observer();
    const { thread } = await first.call("thread/start", { cwd: work, model: "rcjob-mock", modelProvider: "probe" });
    const threadId = thread.id;
    const { turn } = await first.call("turn/start", {
        threadId, input: input("RCJOB_ECHO:fromCodex"), clientUserMessageId: crypto.randomUUID(),
    });
    await lab.waitFor(() => lifecycle(first.events, threadId, turn.id).includes("turn/completed"), 45);
    const header = await first.call("conversation/resolve", { threadId });
    const claude = await change(second, header, "claude", "sonnet", "medium", "subscription");
    assert.equal(routes.size, 0);
    await Promise.all([subscribe(first, threadId), subscribe(second, threadId)]);
    const params = { threadId, inputId: crypto.randomUUID(), input: input("synthetic-from-Claude"),
        ifActive: "queue", expectedRevision: claude.revision };
    const before = messages.length;
    refuseRouteWrite = true;
    try {
        await second.call("conversation/input/submit", params);
        const refusal = await lab.waitFor(async () => {
            const status = await second.call("conversation/input/read", { threadId, inputId: params.inputId });
            return status.disposition !== "claimed" && status;
        }, 25);
        assert.equal(refusal.disposition, "notStarted", JSON.stringify(refusal));
        assert(refusal.retryable && refusal.reason.startsWith("routeUnavailable:"), JSON.stringify(refusal));
        assert.equal(messages.length, before);
    } finally {
        refuseRouteWrite = false;
    }
    const accepted = await complete(second, { ...params, retryAttempt: 1 });
    assert.deepEqual([...routes.values()], ["subscription"]);
    assert(messages.slice(before).flatMap(body => JSON.parse(body)).some(({ content }) => {
        const texts = Array.isArray(content) ? content.map(part => part.text ?? "") : [];
        const note = texts[texts.findIndex(text => text.includes("synthetic-from-Claude")) + 1] ?? "";
        return note.startsWith("<remotecoder_note>") && note.includes("The user has just switched this chat from") && note.includes("fromCodex");
    }), "Claude did not receive the quoted conversation after the user's words");
    const back = await change(first, claude, "codex", "rcjob-mock");
    const cursor = await subscribe(first, threadId);
    const document = "<delivery><status>Ready</status></delivery>";
    const returned = await complete(first, {
        threadId, inputId: crypto.randomUUID(), input: input(document),
        ifActive: "queue", expectedRevision: back.revision,
    });
    const replay = await first.call("daemon/replayNotifications", cursor);
    const history = await first.call("thread/items/list", { threadId, turnId: returned, limit: 20 });
    const row = history.data.find(entry => entry.item.type === "userMessage").item;
    assert.equal(row.content[0].text, document);
    assert.equal(row.rcInput.kind, "xml");
    assert.equal(row.rcInput.preview, "Ready");
    for (const events of [first.events, second.events, replay.notifications.map(entry => entry.message)]) {
        const input = events.find(e => e.method === "item/completed" && e.params?.item?.id === row.id);
        assert.deepEqual(input?.params.item.rcInput, row.rcInput);
    }
    for (const client of [first, second]) {
        for (const turnId of [accepted, returned]) {
            assert.deepEqual(lifecycle(client.events, threadId, turnId), ["turn/started", "turn/completed"]);
            checkItemEvents(client.events, threadId, turnId);
        }
    }
    await Promise.all([
        checkHistory(first, threadId, [turn.id, accepted, returned], "asc"),
        checkHistory(second, threadId, [returned, accepted, turn.id], "desc"),
        checkHistory(first, threadId, [accepted], "desc", accepted),
    ]);
    assert(codexInputs.at(-1).includes("synthetic-from-Claude"));
    console.log(JSON.stringify({ codexOrigin: threadId, accepted, returned, routeMismatch: "notStarted", retry: 1 }));
}

function changeStoppedStore(change) {
    const db = new Database(lab.path(".remote-coder/chats/chats.sqlite3"), { readwrite: true });
    try {
        change(db);
    } finally {
        db.close();
    }
}

async function restartBeforeFirstSend(client, threadId, phase) {
    const { thread } = await client.call("thread/start", {
        cwd: work, modelProvider: "probe", model: "rcjob-mock", approvalPolicy: "never", sandbox: "danger-full-access",
    });
    const inputId = crypto.randomUUID();
    await lab.stop();
    if (await lab.hasNativeDaemon(lab.nativeDefault)) assert.equal(await lab.stopNativeDaemon(lab.nativeDefault), 0);
    changeStoppedStore(db => {
        db.run(`INSERT INTO members(native,chat,harness,model_provider,state,coverage,created_at)
            SELECT ?,id,'codex',target,'minted',0,unixepoch() FROM chats WHERE id=?`, thread.id, threadId);
        db.run(`INSERT INTO inputs(chat,producer,input,fingerprint,disposition,attempt,revision,member,provider,mode,created_at,updated_at)
            SELECT id,'operator',?,'lost',?,1,revision,?,'codex','start',unixepoch(),unixepoch() FROM chats WHERE id=?`,
            inputId, phase, thread.id, threadId);
        assert.equal(db.query("SELECT chat FROM members WHERE native=?").get(thread.id).chat, threadId);
    });
    await lab.start();
    const first = await observer();
    const recovered = await lab.waitFor(async () => {
        const receipt = await first.call("conversation/input/read", { threadId, inputId });
        return receipt.disposition !== phase && receipt;
    }, 25);
    if (phase === "claimed") {
        assert.equal(recovered.disposition, "notStarted");
        assert.equal(recovered.reason, "gatewayRestartedBeforeSend");
        assert.equal(recovered.retryable, true);
    } else {
        assert.equal(recovered.disposition, "unknown");
        assert.equal(recovered.reason, "inactiveUnknown");
        assert(!recovered.retryable);
    }
    console.log(JSON.stringify({ phase, disposition: recovered.disposition, reason: recovered.reason }));
    assert.equal(model.requests.length, 0);
    return { first, stale: thread.id };
}

async function run() {
    const seedClient = await observer();
    const peer = await observer();
    const threadId = await seed(seedClient);
    const header = await seedClient.call("conversation/resolve", { threadId });
    assert.equal(header.threadId, threadId);
    const effort = header.selection.effort === "high" ? "medium" : "high";
    let unchanged = header;
    for (let i = 0; i < 2; i++) {
        const noOp = await seedClient.call("conversation/settings/update", {
            threadId, requestId: crypto.randomUUID(), expectedRevision: unchanged.revision, selection: header.selection,
        });
        assert.equal(noOp.status, "saved");
        unchanged = noOp.conversation;
        assert.equal(unchanged.switched, false);
    }
    const same = await change(seedClient, unchanged, "claude", "sonnet", effort);
    assert.equal(same.selection.effort, effort);
    if (header.actions.includes("voice")) assert(same.actions.includes("voice"), "An effort edit disabled voice");
    const codex = await change(seedClient, same, "codex", "rcjob-mock");
    assert.equal(messages.filter(body => body.includes("synthetic-opening")).length, 1);
    assert.equal((await peer.call("conversation/resolve", { threadId })).revision, codex.revision);
    const claimed = await restartBeforeFirstSend(seedClient, threadId, "claimed");
    const { first, stale } = await restartBeforeFirstSend(claimed.first, threadId, "sending");
    const second = await observer();
    const [oldCursor] = await Promise.all([subscribe(first, threadId), subscribe(second, threadId)]);
    const crossing = {
        inputId: crypto.randomUUID(), threadId, input: input("RCJOB_ECHO:crossing"), ifActive: "queue",
        expectedRevision: codex.revision,
    };
    const native = await complete(first, crossing);
    assert.equal(model.requests.length, 1);
    const carried = JSON.parse(codexInputs[0]).filter(item => item.type === "message")
        .map(item => ({ role: item.role, text: item.content.map(part => part.text ?? "").join("\n") }));
    const places = [
        ["developer", "[RemoteCoder: conversation carried over from another model starts here.]"],
        ["user", "synthetic-opening"],
        ["assistant", "synthetic-claude-reply"],
        ["developer", "The user has just switched this chat from"],
        ["user", "RCJOB_ECHO:crossing"],
    ].map(([role, text]) => carried.findIndex(item => item.role === role && item.text.includes(text)));
    assert(places.every((place, i) => place > (places[i - 1] ?? -1)), "Codex did not receive the conversation as native items: " + places);
    for (const client of [first, second]) {
        assert.deepEqual(lifecycle(client.events, threadId, native), ["turn/started", "turn/completed"]);
    }
    const abandoned = new Set([stale, claimed.stale]);
    const accepted = [];
    for (const file of new Bun.Glob("**/rollout-*.jsonl").scanSync({ cwd: lab.root, absolute: true, dot: true })) {
        const records = (await Bun.file(file).text()).trim().split("\n").map(line => JSON.parse(line));
        const id = records[0].payload.id;
        if (abandoned.has(id)) {
            assert(records.every(record => record.type === "session_meta"), "An unused destination received work");
        } else {
            assert(records.some(record => record.type === "input_acceptance"));
            accepted.push({ id, file });
        }
    }
    assert.equal(accepted.length, 1);
    const [{ id: alias, file: rollout }] = accepted;
    assert(alias && alias !== threadId);
    console.log(JSON.stringify({ restartedBeforeSend: true, freshDestination: true }));
    assert.equal((await first.call("conversation/resolve", { threadId: alias })).threadId, threadId);
    const back = await change(second, codex, "claude", "sonnet");
    await lab.stop();
    changeStoppedStore(db => {
        assert.equal(db.run(`UPDATE inputs SET disposition='sending',turn=NULL
            WHERE chat=? AND input=? AND turn=? AND disposition='accepted'`, threadId, crossing.inputId, native).changes, 1);
        assert.equal(db.run("UPDATE timeline SET switch=NULL WHERE chat=? AND turn=?", threadId, native).changes, 1);
        db.run("UPDATE chats SET accepted_revision=0,cwd='' WHERE id=?", threadId);
    });
    await lab.start();
    const live = await observer();
    const receipt = await confirmed(live, threadId, crossing.inputId, "accepted");
    assert.equal(receipt.turnId, native);
    assert.equal((await live.call("conversation/input/submit", crossing)).turnId, native);
    assert.equal(model.requests.length, 1);
    console.log(JSON.stringify({ lostAcknowledgement: "reconciled", exactTurn: true, modelRequests: 1 }));
    const disconnected = await observer();
    const recovered = await live.call("conversation/resolve", { threadId: alias });
    assert.equal(recovered.revision, back.revision);
    assert.equal(recovered.cwd, work);
    assert.equal(recovered.threadId, threadId);
    const afterRestart = await live.call("conversation/subscriptions/set", { threadIds: [threadId], cursors: [oldCursor] });
    assert.equal(afterRestart.subscriptions[0].resyncRequired, true);
    assert.notEqual(afterRestart.subscriptions[0].epoch, oldCursor.epoch);
    await subscribe(live, threadId);
    const cursor = await subscribe(disconnected, threadId);
    disconnected.close();
    const inputId = crypto.randomUUID();
    const automation = `<automation><name>Wake</name><run_id>${inputId}</run_id><task>synthetic-self-wake</task><summary>Scheduled</summary><event>{}</event></automation>\n`;
    const wake = await complete(live, { threadId: alias, inputId, input: input(automation),
        automation: { id: "synthetic-wake", runId: inputId }, constraints: { access: "full-access", cwd: work }, ifActive: "queue" });
    assert.equal(model.requests.length, 1);
    assert(messages.some(body => body.includes("synthetic-self-wake") && body.includes("crossing")));
    assert.deepEqual(lifecycle(live.events, threadId, wake), ["turn/started", "turn/completed"]);
    const returning = await observer();
    await subscribe(returning, threadId, [cursor]);
    const replay = await returning.call("daemon/replayNotifications", cursor);
    assert(!replay.evictedBefore);
    const missed = replay.notifications.map(entry => entry.message);
    assert.deepEqual(lifecycle(missed, threadId, wake), ["turn/started", "turn/completed"]);
    assert(!missed.some(event => event.method.endsWith("/delta")));
    checkItemEvents(missed, threadId, wake);
    const history = await returning.call("thread/items/list", { threadId, turnId: wake, limit: 20 });
    const row = history.data.find(entry => entry.item.type === "userMessage").item;
    assert.equal(row.content[0].text, automation);
    assert.equal(row.rcInput.kind, "automation");
    assert.equal(row.rcInput.runs[0].summary, "Scheduled");
    for (const events of [live.events, missed]) {
        const input = events.find(e => e.method === "item/completed" && e.params?.item?.id === row.id);
        assert.deepEqual(input?.params.item.rcInput, row.rcInput);
    }
    const rows = await returning.call("thread/list", { limit: 50 });
    assert(!rows.data.some(row => row.id === alias || abandoned.has(row.id)), "A private destination leaked into history");
    const turns = await returning.call("thread/turns/list", { threadId, limit: 20, sortDirection: "asc" });
    for (const turn of [native, wake]) assert.equal(turns.data.filter(row => row.id === turn).length, 1);
    for (const [id, provider] of [[native, "codex"], [wake, "claude"]]) {
        const marker = turns.data.find(row => row.id === id).rcSwitch;
        assert.equal(marker.provider, provider);
        assert.equal(marker.coverage, "complete");
    }
    await checkHistory(returning, threadId, [turns.data[0].id, native, wake], "asc");
    const busy = await busySwitch(live, returning, recovered, alias);
    const policies = await checkScopedAccess(live, threadId, rollout);
    await lab.stop();
    const missing = "claude-turn-synthetic-gap";
    changeStoppedStore(db => {
        db.run("UPDATE chats SET position=position+1 WHERE id=?", threadId);
        db.run(`INSERT INTO timeline(chat,position,member,turn)
            SELECT id,position,id,? FROM chats WHERE id=?`, missing, threadId);
    });
    await lab.start();
    const withGap = await observer();
    const afterGap = await withGap.call("thread/turns/list", { threadId, limit: 30, itemsView: "notLoaded" });
    assert.equal(afterGap.rcUnavailableTurns[0].id, missing);
    assert(afterGap.data.some(turn => turn.id === native));
    const gapItems = await withGap.call("thread/items/list", { threadId, limit: 3, sortDirection: "desc" });
    assert.equal(gapItems.data[0].item.type, "rcHistoryUnavailable");
    assert(gapItems.data.some(entry => entry.turnId !== missing));
    console.log(JSON.stringify({ missingTurn: "marked", olderHistory: "readable" }));
    console.log(JSON.stringify({ threadId, busy, policies, revisions: [codex.revision, back.revision], codexRequests: model.requests.length,
        observedClients: 2, handoff: "opening + return delta", native, wake, replay: lifecycle(missed, threadId, wake), turns: turns.data.length }));
}

try {
    await Promise.all([mkdir(work), mkdir(lab.path(".claude")), installPackage(lab, await realpath(runtime))]);
    await writeProviderConfig(lab, model);
    lab.router = startStubRouter({ url: "http://127.0.0.1:" + router.port, key: "synthetic" });
    await lab.writeGatewayEnv(["RC_CLAUDE_ENABLED=true", "RC_CLAUDE_HOME=" + lab.path(".claude"),
        "RC_CLAUDE_PATH=" + claude, "RC_CODEX_GATEWAY_EXTERNAL_PROVIDERS_FILE=" + lab.path("external-providers.json")]);
    await lab.start();
    await run();
    await codexOrigin();
    await checkWaits({ lab, binary, observer, model, change, messages });
} catch (error) {
    console.error(String(error.stack ?? error).replaceAll(lab.token, "[redacted]"), lab.root);
    process.exitCode = 1;
} finally {
    releaseHeld();
    await lab.stop();
    if (await lab.hasNativeDaemon(lab.nativeDefault)) assert.equal(await lab.stopNativeDaemon(lab.nativeDefault), 0);
    await lab.router?.stop(true);
    await router.stop(true);
    await model.server.stop(true);
    if (!process.exitCode) await lab.removeRoot();
}
