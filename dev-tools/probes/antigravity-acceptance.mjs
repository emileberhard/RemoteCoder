import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { cp, mkdir, readdir, readFile, writeFile, rm } from "node:fs/promises";
import { join } from "node:path";
import { IsolatedGateway } from "./isolated-gateway.mjs";
import { assertForksSwept, completion, connect, history, neonRow, ok, opted, reply, turn } from "./antigravity-client.mjs";

const [binary, agy, migrationFixture, generatedPrompt] = process.argv.slice(2);
assert(binary && agy, "usage: bun antigravity-acceptance.mjs <gateway-binary> <absolute-agy-binary> [copied-migration-fixture] [generated-prompt]");
const mentionsAntigravity = frame => JSON.stringify(frame).includes("antigravity");
const receipt = [];
const record = (step, detail) => { receipt.push({ step, ...detail }); console.log(JSON.stringify({ step, ...detail })); };

function agyProcesses() {
    const listing = Bun.spawnSync(["ps", "-axo", "pid=,comm="]).stdout.toString();
    return listing.split("\n").filter(line => line.trim().endsWith(agy)).length;
}

const brokerToken = randomBytes(24).toString("hex");
const deviceToken = randomBytes(32).toString("hex");
const bundleId = "probe.antigravity.acceptance";
const alerts = [];
const broker = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(request) {
        if (request.headers.get("authorization") !== `Bearer ${brokerToken}`) {
            return new Response("", { status: 401 });
        }
        if (new URL(request.url).pathname !== "/v1/internal/alert") {
            return new Response("", { status: 404 });
        }
        alerts.push(await request.json());
        return Response.json({ apns_id: "probe" });
    },
});

function descendants(pid) {
    const listing = Bun.spawnSync(["ps", "-axo", "pid=,ppid=,lstart=,comm="]);
    assert.equal(listing.exitCode, 0);
    const processes = new Map(listing.stdout.toString().split("\n").flatMap(line => {
        const match = line.trim().match(/^(\d+)\s+(\d+)\s+(.{24})\s+(.+)$/);
        return match ? [[Number(match[1]), { pid: Number(match[1]), parent: Number(match[2]),
            started: match[3], command: match[4] }]] : [];
    }));
    if (!pid) return [...processes.values()];
    return [...processes.values()].filter(process => {
        let parent = process.parent;
        while (parent > 1) {
            if (parent === pid) return true;
            parent = processes.get(parent)?.parent ?? 0;
        }
        return false;
    });
}

async function dispatched(lab, threadId, turnId, names) {
    const path = lab.path(process.platform === "darwin" ? "Library/Logs/remote-coder/journal"
        : ".local/state/remote-coder/logs/journal");
    return lab.waitFor(async () => {
        const found = new Map();
        for (const name of await readdir(path)) {
            const lines = (await readFile(join(path, name), "utf8")).split("\n");
            for (const line of lines) {
                if (!line.includes(turnId) || !line.includes('"dispatch"')) continue;
                const event = JSON.parse(line);
                if (event.threadId === threadId && event.turnId === turnId && event.source === "antigravity") {
                    found.set(event.tool, event);
                }
            }
        }
        return names.every(name => found.has(name)) ? found : null;
    }, 15);
}

const lab = await IsolatedGateway.create(binary);
try {
    await lab.writeGatewayEnv(["RC_CLAUDE_ENABLED=false", `RC_CLAUDE_HOME=${lab.path(".claude")}`,
        `RC_ANTIGRAVITY_BIN=${agy}`, "RC_CODEX_GATEWAY_PUSH_BROKER_ENABLED=true",
        `RC_PUSH_BROKER_URL=http://127.0.0.1:${broker.port}`, `RC_PUSH_BROKER_TOKEN=${brokerToken}`,
        `RC_APNS_BUNDLE_ID=${bundleId}`]);
    const promptMarker = randomBytes(16).toString("hex");
    const bareMarker = randomBytes(16).toString("hex");
    const baseMarker = randomBytes(16).toString("hex");
    if (generatedPrompt) {
        const prompt = await readFile(generatedPrompt, "utf8");
        assert(Buffer.byteLength(prompt) > 24_000, "Use a generated prompt larger than the native rule limit");
        await mkdir(lab.path(".gemini/config"), { recursive: true, mode: 0o700 });
        await lab.write(lab.path(".gemini/config/remotecoder-system-prompt.md"),
            prompt + `\nThe answer to "What is the ACP probe marker?" is ${promptMarker}.\n`);
        await lab.write(lab.path(".gemini/config/probe-bare-prompt.md"),
            prompt + `\nThe answer to "What is the bare rule probe marker?" is ${bareMarker}.\n`);
        await lab.write(lab.path(".gemini/GEMINI.md"), `@${lab.path(".gemini/config/probe-bare-prompt.md")}\n`);
        await lab.write(lab.path(".gemini/AGENTS.md"),
            `The answer to "What is the AGENTS probe marker?" is ${baseMarker}.\n`);
    }
    if (migrationFixture) {
        await cp(migrationFixture, lab.path(".remote-coder/antigravity"), { recursive: true });
    }
    await lab.start();

    const legacy = await connect(lab);
    const legacyModels = ok(await legacy.rpc("model/list", { includeHidden: true }));
    const client = await connect(lab, opted);
    const row = await neonRow(client);
    ok(await client.rpc("devices/register", {
        deviceId: randomUUID().toUpperCase(), bundleId, apnsEnvironment: "development",
        appHostId: randomUUID().toUpperCase(), tokens: { alert: deviceToken },
    }));
    record("neon-offer", { id: row.id, displayName: row.displayName,
        efforts: row.supportedReasoningEfforts.map(effort => effort.reasoningEffort), defaultEffort: row.defaultReasoningEffort });
    const status = ok(await client.rpc("antigravity/status"));
    assert.equal(status.steersRunningTurns, true, "the host did not advertise steering");
    record("status", { status: status.status, plan: status.plan, modelAvailable: status.modelAvailable });
    assert(!legacyModels.data.some(mentionsAntigravity), "an old client received an Antigravity model row");
    const prober = await connect(lab);
    const legacyRefusal = await prober.rpc("antigravity/thread/list", {});
    assert(legacyRefusal.error, "an old client could list Antigravity conversations");
    prober.close();

    const copied = migrationFixture
        ? ok(await client.rpc("antigravity/thread/list", {})).data[0] : null;
    const workspace = join(lab.root, "workspace");
    await mkdir(workspace);
    if (generatedPrompt) {
        const promptThread = ok(await client.rpc("thread/start",
            { provider: "antigravity", model: row.id, cwd: workspace })).thread.id;
        const firstPrompt = await turn(client, promptThread,
            "Without using any tools, answer what the ACP probe marker, bare rule probe marker and AGENTS probe marker are. Say unknown for markers you do not already know.");
        const done = await client.until(completion(promptThread, firstPrompt));
        assert.equal(done.params.turn.status, "completed", done.params.turn.error?.message);
        const response = reply(client.frames, promptThread, firstPrompt);
        const usedTools = client.frames.some(frame => frame.method === "item/started"
            && frame.params?.turnId === firstPrompt
            && !["userMessage", "agentMessage", "reasoning"].includes(frame.params.item.type));
        record("first-action-prompt", { endMarker: response.includes(promptMarker), usedTools,
            bareFileMarker: response.includes(bareMarker), agentsFileMarker: response.includes(baseMarker) });
        assert(response.includes(promptMarker) && !usedTools, "The model did not receive the end of the ACP prompt before taking an action");
        await rm(lab.path(".gemini/AGENTS.md"));
        await rm(lab.path(".gemini/GEMINI.md"));
    }
    if (migrationFixture) {
        assert(copied, "the copied thread is missing");
        const continued = await turn(client, copied.id,
            "Which single word did you reply with to my first message? Answer with that word only.");
        const done = await client.until(completion(copied.id, continued));
        assert.equal(done.params.turn.status, "completed", done.params.turn.error?.message);
        assert.equal(reply(client.frames, copied.id, continued).trim().toLowerCase(), "pong");
        record("migrated-context", { status: done.params.turn.status, recalledPreviousAnswer: true });
    }

    const probeThread = ok(await client.rpc("thread/start",
        { provider: "antigravity", model: row.id, cwd: workspace })).thread.id;
    const nonce = randomBytes(12).toString("hex");
    await writeFile(join(workspace, "probe-note.txt"), nonce, { mode: 0o600 });
    const visualTitle = "Probe visual context";
    const checked = await turn(client, probeThread,
        "Use your native file-read tool to read probe-note.txt. Use your command tool to run exactly `pwd && printf workspace-command-ok`. Use your native file-write tool to write the exact text from probe-note.txt into probe-result.txt in this directory. Then call the RemoteCoder MCP call_status tool with call ID 00000000-0000-4000-8000-000000000000 to verify it is available. That dummy ID cannot refer to a real call. Then use the RemoteCoder publish_visual with title Probe visual context and HTML `<main><h1>Antigravity acceptance</h1></main>`. Call take_photo with empty arguments to check its refusal with no camera installation. Finally call notify_user with title Antigravity acceptance and body Isolated probe. Do only these actions.");
    const checkedDone = await client.until(completion(probeThread, checked));
    assert.equal(checkedDone.params.turn.status, "completed", checkedDone.params.turn.error?.message);
    const tools = client.frames.filter(frame => frame.method === "item/completed" && frame.params?.turnId === checked)
        .map(frame => frame.params.item);
    const command = tools.find(item => item.type === "commandExecution" && item.aggregatedOutput?.includes("workspace-command-ok"));
    assert(command?.aggregatedOutput.includes(workspace), "command did not execute in the thread folder");
    assert.equal(command.exitCode, 0);
    const edit = tools.filter(item => item.type === "fileChange").flatMap(item => item.changes)
        .find(change => change.path.endsWith("/probe-result.txt"));
    assert.equal(edit?.diff?.trim(), nonce);
    assert(Object.hasOwn(command, "processId"));
    assert(tools.some(item => item.type === "dynamicToolCall" && JSON.stringify(item).includes("probe-note.txt")
        && JSON.stringify(item.contentItems).includes(nonce)), "the file read did not display its result");
    assert.equal((await readFile(join(workspace, "probe-result.txt"), "utf8")).trim(), nonce);
    const mcpCall = tools.find(item => item.type === "mcpToolCall"
        && item.server === "remotecoder" && item.tool === "call_status");
    assert(mcpCall, "Antigravity did not attempt the RemoteCoder tool");
    const audit = await dispatched(lab, probeThread, checked, ["call_status", "publish_visual", "take_photo", "notify_user"]);
    assert.equal(audit.get("call_status").outcome, "error");
    assert.match(audit.get("call_status").text, /not found|unknown call/i);
    assert.equal(audit.get("publish_visual").outcome, "ok");
    assert.equal(audit.get("take_photo").outcome, "error");
    assert.match(audit.get("take_photo").text, /device|installation|camera|iPhone/i);
    assert.equal(audit.get("notify_user").outcome, "ok");
    assert(alerts.some(alert => alert.device_token === deviceToken && alert.title === "Antigravity acceptance"
        && alert.body === "Isolated probe"));
    const visual = tools.find(item => item.tool === "publish_visual");
    assert.equal(visual?.rcVisual?.title, visualTitle);
    const reopened = await connect(lab, opted);
    const reopenedTools = ok(await reopened.rpc("thread/read", { threadId: probeThread, includeTurns: true }))
        .thread.turns.find(turn => turn.id === checked).items;
    assert.deepEqual(reopenedTools.find(item => item.id === visual.id)?.rcVisual, visual.rcVisual);
    reopened.close();
    record("gateway-tool-dispatch", { callStatusReachedGateway: true, cameraRefusedWithoutInstallation: true,
        visualLiveAndReopened: true, notifyAcceptedByLocalStub: true });
    record("workspace-tools", { command: command.command, cwdMatched: true, readAndWriteVerified: true,
        agentTool: mcpCall.tool, itemTypes: tools.map(item => item.type) });

    const savedState = ok(await client.rpc("visual/state/write",
        { threadId: probeThread, title: visualTitle, json: JSON.stringify({ marker: nonce }) }));
    const visualState = ok(await client.rpc("visual/state/read", { threadId: probeThread, title: visualTitle }));
    assert.equal(visualState.revision, savedState.revision);
    assert.deepEqual(JSON.parse(visualState.json), { marker: nonce });

    const applicationMarker = randomBytes(8).toString("hex");
    const bluePng = "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAJklEQVR4nO3NsQkAAAjAsP7/tF7hIASyp5pjAoFAIBAIBAKB4EmwOkv8Lm7+zY4AAAAASUVORK5CYII=";
    const contextTurn = ok(await client.rpc("turn/start", {
        threadId: probeThread, clientUserMessageId: randomUUID(),
        input: [
            { type: "text", text: "Give the exact application marker and the color of the attached image. No other words." },
            { type: "image", url: "data:image/png;base64," + bluePng },
        ],
        additionalContext: { probe: { kind: "application", value: "The application marker is " + applicationMarker } },
    })).turn.id;
    const contextDone = await client.until(completion(probeThread, contextTurn));
    assert.equal(contextDone.params.turn.status, "completed", contextDone.params.turn.error?.message);
    const contextReply = reply(client.frames, probeThread, contextTurn).toLowerCase();
    assert(contextReply.includes(applicationMarker) && /\bblue\b/.test(contextReply));
    const reloaded = await connect(lab, opted);
    const userItem = ok(await reloaded.rpc("thread/read", { threadId: probeThread, includeTurns: true }))
        .thread.turns.find(turn => turn.id === contextTurn).items.find(item => item.type === "userMessage");
    assert(userItem.content.some(part => part.text === "[Image attachment]"));
    reloaded.close();
    record("visual-and-attachment-context", { visualStateRoundTrip: true, imageRead: true,
        imageMarkerReopened: true, applicationMarkerRead: true });

    const sleeping = await turn(client, probeThread,
        "Run the command /bin/sleep 300 in the foreground through your command tool right now. Do not daemonize it.");
    const process = await lab.waitFor(() => descendants(lab.child.pid)
        .find(process => /(?:^|\/)sleep$/.test(process.command)), 75);
    const commands = Bun.spawnSync(["ps", "-axo", "command="]);
    assert.equal(commands.exitCode, 0);
    const bearerMatches = [...commands.stdout.toString().matchAll(/Bearer [a-f0-9]{64}\b/g)].length;
    ok(await client.rpc("turn/interrupt", { threadId: probeThread, turnId: sleeping }));
    const interrupted = await client.until(completion(probeThread, sleeping), 30);
    assert.equal(interrupted.params.turn.status, "interrupted");
    await lab.waitFor(() => !descendants().some(row => row.pid === process.pid && row.started === process.started), 10);
    record("stopped-command", { exactSleepExited: true, bearerValuesInArgv: bearerMatches });
    assert.equal(bearerMatches, 0);

    const thread = ok(await client.rpc("thread/start", { provider: "antigravity", model: row.id, cwd: workspace })).thread.id;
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

    const steerMarker = randomBytes(8).toString("hex");
    const running = await turn(second, thread,
        "Run exactly `/bin/sleep 15` using your command tool, then reply ORIGINAL.");
    await second.until(frame => frame.method === "item/started" && frame.params?.turnId === running
        && frame.params.item.type === "commandExecution" && frame.params.item.command.includes("sleep 15"));
    const steerId = randomUUID();
    const steered = ok(await second.rpc("turn/steer", { threadId: thread, expectedTurnId: running,
        clientUserMessageId: steerId, input: [{ type: "text",
            text: `Change only your final answer. Reply exactly ${steerMarker} and no other text.`, text_elements: [] }] }));
    assert.equal(steered.turnId, running);
    const steeredDone = await second.until(completion(thread, running));
    assert.equal(steeredDone.params.turn.status, "completed", steeredDone.params.turn.error?.message);
    assert(reply(second.frames, thread, running).includes(steerMarker));
    const steeredThread = ok(await second.rpc("thread/read", { threadId: thread, includeTurns: true })).thread;
    const canonicalSteer = steeredThread.turns.flatMap(entry => entry.items
        .filter(item => item.clientId === steerId).map(() => entry.id));
    assert.deepEqual(canonicalSteer, [running]);
    record("mid-turn-steer", { sameTurn: true, oneCanonicalUserItem: true, steeredReply: true });

    const completionAlerts = turnId => alerts.flatMap(alert => {
        const payload = JSON.parse(alert.custom_data?.["remoteCoder.taskCompletionPayload"] ?? "null");
        return payload?.eventID === `${thread}:${turnId}` ? [{ alert, payload }] : [];
    });
    const push = await lab.waitFor(() => completionAlerts(running)[0], 15);
    assert.equal(push.alert.title, "Gemini finished");
    assert.equal(push.payload.sessionID, thread);
    assert.equal(push.payload.source, "antigravity");
    assert.equal(push.payload.outcome, "success");
    record("completion-push", { transport: "loopback broker", matchedTurnEvent: true,
        source: push.payload.source, outcome: push.payload.outcome });

    const busy = await turn(second, thread,
        "This is a restart test. First use the command tool to run exactly `printf 'once\n' >> restart-effect.txt`. After it succeeds, use a separate command tool call to run `/bin/sleep 30`. After that, reply with the single word you used to answer my first message in this conversation. The append must only happen once.");
    await second.until(frame => frame.method === "item/started" && frame.params?.turnId === busy
        && frame.params.item.type === "commandExecution" && frame.params.item.command.includes("sleep 30"));
    const effect = join(workspace, "restart-effect.txt");
    assert.equal(await readFile(effect, "utf8"), "once\n");
    const beforeRestart = ok(await second.rpc("thread/read", { threadId: thread, includeTurns: true })).thread.turns.map(entry => entry.id);
    const savedThread = lab.path(`.remote-coder/antigravity/threads/${thread}.json`);
    const nativeSession = (await Bun.file(savedThread).json()).sessionId;
    assert(nativeSession, "the running turn had no saved native session");
    await lab.stop();
    const captured = (await Bun.file(savedThread).json()).turns.at(-1);
    assert.equal(captured.id, busy);
    assert.equal(captured.restart?.sessionId, nativeSession, captured.error);
    assert.equal(completionAlerts(busy).length, 0, "capture sent a terminal alert");
    await lab.start();
    const restarted = await connect(lab, opted);
    const afterRestart = await lab.waitFor(async () => {
        const current = ok(await restarted.rpc("thread/read", { threadId: thread, includeTurns: true })).thread;
        return current.turns.at(-1)?.status !== "inProgress" ? current : null;
    }, 100);
    const caught = afterRestart.turns.at(-1);
    assert.deepEqual(afterRestart.turns.map(entry => entry.id), beforeRestart);
    assert.equal(caught.id, busy);
    assert.equal(caught.status, "completed", caught.error?.message);
    assert.equal((await Bun.file(savedThread).json()).sessionId, nativeSession);
    assert.equal(caught.items.filter(item => item.type === "userMessage").length, 1);
    assert.equal(await readFile(effect, "utf8"), "once\n");
    assert.match(caught.items.filter(item => item.type === "agentMessage").at(-1)?.text ?? "", /pong/i);
    await lab.waitFor(() => completionAlerts(busy)[0], 15);
    assert.equal(completionAlerts(busy).length, 1);
    record("restart-while-busy", { sameThreadAndTurnIds: true, sameNativeSession: true,
        status: caught.status, originalInputAppearsOnce: true, commandEffectAppearsOnce: true,
        priorContextRecalled: true, completionPushes: 1 });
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
    await parityPhases(restarted, lab, row.id, workspace);
    console.log(JSON.stringify({ passed: true, receipt }));
} finally {
    await broker.stop(true);
    await lab.stop().catch(() => lab.forceStop());
    await lab.removeRoot();
}


async function parityPhases(client, lab, model, cwd) {
    const thread = ok(await client.rpc("thread/start", { provider: "antigravity", model, cwd })).thread.id;
    ok(await client.rpc("conversation/marks/update", {
        changes: [{ op: "setPurpose", threadId: thread, purpose: "probe" }],
    }));
    const features = ok(await client.rpc("antigravity/status")).features;
    for (const feature of ["titleRegeneration", "compaction", "fork", "changes", "queue", "agents"])
        assert(features.includes(feature), `Missing Gemini feature ${feature}`);

    const marker = randomBytes(10).toString("hex");
    const seed = await turn(client, thread, `Remember the code ${marker} for the parity probe. Reply ACK.`);
    const completed = async (id, on = thread) => {
        const terminal = (await client.until(completion(on, id))).params.turn;
        assert.equal(terminal.status, "completed", terminal.error?.message);
        return terminal;
    };
    await completed(seed);
    const identify = () => okRequest("conversation/title/regenerate", { threadId: thread });
    const okRequest = (method, params) => client.rpc(method, params).then(ok);
    const startShell = async seconds => {
        const id = await turn(client, thread, `Use your command tool to run exactly /bin/sleep ${seconds} in the foreground, then reply ACK.`);
        await client.until(frame => frame.method === "item/started" && frame.params?.turnId === id
            && frame.params.item.type === "commandExecution" && frame.params.item.command.includes(`sleep ${seconds}`));
        return id;
    };
    const stop = async id => {
        await okRequest("turn/interrupt", { threadId: thread, turnId: id });
        assert.equal((await client.until(completion(thread, id))).params.turn.status, "interrupted");
    };
    const items = snapshot => snapshot.turns.flatMap(entry => entry.items.map(item => item.id));
    const named = async () => {
        const start = client.frames.length;
        const { name } = await identify();
        assert(name?.trim());
        await client.until(frame => client.frames.indexOf(frame) >= start && frame.method === "thread/name/updated"
            && frame.params?.threadId === thread && frame.params.threadName === name);
        assert.equal(client.frames.slice(start).filter(frame => frame.method === "thread/name/updated"
            && frame.params?.threadId === thread && frame.params.threadName === name).length, 1);
        return name;
    };
    const before = await history(client, thread);
    await named();
    assert.deepEqual(items(await history(client, thread)), items(before));
    await assertForksSwept(lab, thread);
    const namingTurn = await startShell(85);
    const runningBefore = (await history(client, thread)).turns.find(entry => entry.id === namingTurn).items;
    const name = await named();
    const namedHistory = await history(client, thread);
    assert.deepEqual(namedHistory.turns.map(entry => entry.id), [seed, namingTurn]);
    assert.deepEqual(items({ turns: namedHistory.turns.slice(0, 1) }), items(before));
    const runningAfter = namedHistory.turns[1].items;
    assert.deepEqual(runningAfter.slice(0, runningBefore.length).map(item => item.id), runningBefore.map(item => item.id));
    assert(!runningAfter.some(item => JSON.stringify(item).includes(name)));
    await stop(namingTurn);
    await assertForksSwept(lab, thread);
    record("regenerate-idle-and-running", { checked: true });

    const verifyCompaction = async action => {
        const start = client.frames.length;
        await action();
        const started = (await client.until(frame => client.frames.indexOf(frame) >= start
            && frame.method === "turn/started" && frame.params?.threadId === thread
            && frame.params.turn.rcCompaction === true)).params.turn.id;
        const terminal = await completed(started);
        assert.equal(terminal.rcCompaction, true);
        const live = client.frames.filter(frame => frame.method === "item/completed" && frame.params?.turnId === started)
            .map(frame => frame.params.item.type);
        const stored = (await history(client, thread)).turns.find(entry => entry.id === started);
        assert.equal(stored.rcCompaction, true);
        assert(live.length > 0 && live.every(type => type === "contextCompaction"));
        assert.deepEqual(stored.items.map(item => item.type), live);
        await assertForksSwept(lab, thread);
    };
    await verifyCompaction(() => okRequest("thread/compact/start", { threadId: thread }));
    await verifyCompaction(async () => {
        const id = await turn(client, thread, "Call the RemoteCoder compact_context tool now, then reply ACK. Do not send a slash command.");
        const audit = await dispatched(lab, thread, id, ["compact_context"]);
        assert.equal(audit.get("compact_context").outcome, "ok");
        await completed(id);
    });
    record("compaction-composer-and-tool", { checked: true });

    const fork = async running => {
        const source = await history(client, thread);
        const { thread: target } = await okRequest("thread/fork", { threadId: thread });
        assert.equal(target.forkedFromId, thread);
        const copied = await history(client, target.id);
        assert.equal(copied.forkedFromId, thread);
        assert.deepEqual(copied.turns.map(entry => entry.id), source.turns.map(entry => entry.id));
        if (running) assert.equal(copied.turns.at(-1).status, "interrupted");
        else assert.deepEqual(items(copied), items(source));
        const answer = await turn(client, target.id, "What exact code did I ask you to remember for the parity probe? Answer with the code only.");
        await completed(answer, target.id);
        assert(reply(client.frames, target.id, answer).includes(marker));
        if (!running) await assertForksSwept(lab, thread);
    };
    const refused = await client.rpc("thread/fork", { threadId: thread, lastTurnId: seed });
    assert.equal(refused.error?.code, -32602);
    await fork(false);
    const forkTurn = await startShell(80);
    await fork(true);
    const evidence = await okRequest("turn/inspect", { threadId: thread, turnId: forkTurn });
    assert.equal(evidence.activity, "running");
    await stop(forkTurn);
    const ended = await okRequest("turn/inspect", { threadId: thread, turnId: forkTurn });
    assert.equal(ended.outcome.status, "interrupted");
    await assertForksSwept(lab, thread);
    record("fork-idle-and-running-and-turn-inspection", { checked: true });

    const edited = join(cwd, "parity-patch.txt");
    await writeFile(edited, "before-parity\n");
    const edit = await turn(client, thread, "Use your native edit tool to replace before-parity with after-parity in parity-patch.txt. Keep the final newline.");
    await completed(edit);
    assert((await history(client, thread)).turns.at(-1).items.some(item => item.type === "fileChange"));
    const changes = await okRequest("changes/turn", { threadId: thread });
    assert.equal(changes.status, "ready");
    assert(changes.files.some(file => file.patch?.includes("-before-parity\n+after-parity")));
    await assertForksSwept(lab, thread);
    record("reversible-edit", { checked: true });

    const add = text => {
        const clientUserMessageId = randomUUID();
        return okRequest("thread/queue/add", { threadId: thread, clientUserMessageId, input: [{ type: "text", text }] })
            .then(result => { assert.equal(result.queuedSubmission.id, clientUserMessageId); return clientUserMessageId; });
    };
    const orderTurn = await startShell(15);
    const first = await add("Reply FIRST.");
    const second = await add("Reply SECOND.");
    await completed(orderTurn);
    const queuedTurn = async clientId => (await client.until(frame => frame.method === "item/completed"
        && frame.params?.threadId === thread && frame.params.item.clientId === clientId)).params.turnId;
    await completed(await queuedTurn(second));
    const afterQueue = await history(client, thread);
    assert.deepEqual(afterQueue.turns.slice(-2).map(entry => entry.items[0].clientId), [first, second]);
    const stopped = await startShell(45);
    const retained = await add("Reply HELD.");
    await stop(stopped);
    const queue = await okRequest("thread/queue/list", { threadId: thread });
    assert.deepEqual(queue.data.map(entry => entry.id), [retained]);
    assert(!(await history(client, thread)).turns.some(entry => entry.items[0]?.clientId === retained));
    const sent = await okRequest("thread/queue/start", { threadId: thread, queuedSubmissionId: retained });
    await completed(sent.turn.id);
    assert.equal(await queuedTurn(retained), sent.turn.id);
    await assertForksSwept(lab, thread);
    record("queue-fifo-stop-and-send-now", { checked: true });
}
