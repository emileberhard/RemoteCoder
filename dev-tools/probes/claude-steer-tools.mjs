import assert from "node:assert/strict";
import { mkdir, readFile, symlink } from "node:fs/promises";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";
import { IsolatedGateway, startStubRouter } from "./isolated-gateway.mjs";

const usage = "Usage: bun dev-tools/probes/claude-steer-tools.mjs CANDIDATE_BINARY [--measure] [--only CASE,CASE]\nRuns the installed Claude CLI against a scripted local model behind an isolated gateway. Steers running turns while commands, subagents, MCP calls, text and thinking are in progress, and proves that a waiting message moves only commands and subagents to the background, that every model reply arrives whole and every command finishes, that sequential commands keep their order, and that each message appears once in history. --measure prints the same timings without requiring a move, for a gateway that lacks the feature. Success removes the isolated home, failure retains it.";
if (process.argv.includes("--help")) {
    console.log(usage);
    process.exit(0);
}
const binary = process.argv[2];
assert(binary && isAbsolute(binary), usage);
const measure = process.argv.includes("--measure");
const only = process.argv.includes("--only") ? process.argv[process.argv.indexOf("--only") + 1].split(",") : null;
const claude = process.env.RC_PROBE_CLAUDE ?? join(homedir(), ".local/bin/claude");
const WORD_MS = 50;
const lab = await IsolatedGateway.create(binary);
const work = lab.path("work");

const words = (label, count = 40) => Array.from({ length: count }, (_, index) => `${label}${index}`).join(" ");
const say = label => ({ type: "text", text: words(label) });
const think = label => ({ type: "thinking", thinking: words(label, 60) });
const mark = name => join(work, name);
const command = (name, seconds, print = "") => ({ type: "tool_use", name: "Bash", input: {
    command: `date +%s%N > ${mark(name)}.start; ${print}sleep ${seconds}; date +%s%N > ${mark(name)}.end; echo ${name}-finished`,
    description: "Probe command", timeout: 60000,
} });
const cases = {
    command: { steps: [[command("command", 20)]], sendAt: 6, moves: true, commands: ["command"] },
    chain: { steps: [[command("chain1", 8)], [command("chain2", 8)], [command("chain3", 8)]], sendAt: 4, moves: true,
        commands: ["chain1", "chain2", "chain3"] },
    writing: { steps: [[say("draft")]], sendAt: 1, after: "model", moves: false, endsTurn: true, commands: [] },
    thinking: { steps: [[think("reason"), say("draft")]], sendAt: 1, after: "model", moves: false, endsTurn: true, commands: [] },
    writingThenCommand: { steps: [[say("draft"), command("writing", 20)]], sendAt: 1, after: "model", moves: true, commands: ["writing"] },
    thinkingThenCommand: { steps: [[think("reason"), command("thinking", 20)]], sendAt: 1, after: "model", moves: true, commands: ["thinking"] },
    large: { steps: [[command("large", 20, "head -c 200000 /dev/zero | tr '\\0' x; echo; ")]], sendAt: 6, moves: true, commands: ["large"] },
    five: { steps: [[command("five", 20)]], sendAt: 6, steers: 5, moves: true, commands: ["five"] },
    subagent: { steps: [[{ type: "tool_use", name: "Agent", input: { description: "Probe subagent", prompt: "case=subtask;",
        subagent_type: "general-purpose", run_in_background: false } }]], sendAt: 4, after: "tool", moves: true, commands: ["subtask"] },
    subtask: { steps: [[command("subtask", 12)]], internal: true },
    mcp: { steps: [[{ type: "tool_use", name: "mcp__probe__slow", input: {} }]], sendAt: 4, after: "tool", moves: false, commands: [] },
    commandAndMcp: { steps: [[command("mixed", 10), { type: "tool_use", name: "mcp__probe__slow", input: {} }]], sendAt: 5, moves: false,
        commands: ["mixed"] },
    sequence: { steps: [[command("sequence1", 7), command("sequence2", 9)]], sendAt: 4, ordered: ["sequence1", "sequence2"],
        commands: ["sequence1", "sequence2"] },
    queued: { steps: [[command("queued", 9)]], sendAt: 5, queue: true, moves: false, commands: ["queued"] },
    ...Object.fromEntries([2.4, 2.6, 2.8, 3, 3.2, 3.4, 3.6, 4].map(seconds => [`becomesMovable${seconds}`,
        { steps: [[command(`edge${seconds}`, seconds)]], sendAt: 0.5, commands: [`edge${seconds}`] }])),
    ...Object.fromEntries([-300, -100, -50, -20, -5, 0, 5, 20, 50, 100, 300].map(ms => [`endsAt${ms}`,
        { steps: [[command(`ends${ms}`, 6)]], endsAt: 6, offset: ms, endsTurn: true, commands: [`ends${ms}`] }])),
};
const selected = Object.entries(cases).filter(([name, spec]) => !spec.internal && (!only || only.includes(name)));
const requestLog = new Map();
const requestsOf = name => requestLog.get(name) ?? requestLog.set(name, []).get(name);
const aborted = [];
const toolLog = new Map();

const caseOf = messages => /case=([\w.-]+);/.exec(JSON.stringify(messages[0].content))?.[1];
const blocksFor = (name, step) => cases[name]?.steps[step] ?? [say(`reply${step}w`)];

function reply(body, name, step, answered) {
    const blocks = blocksFor(name, step).map(block => block.type === "tool_use" ? { ...block, id: `toolu_${crypto.randomUUID().replaceAll("-", "")}` } : block);
    toolLog.set(name, [...toolLog.get(name) ?? [], ...blocks.filter(block => block.type === "tool_use")]);
    const usage = { input_tokens: 32, output_tokens: 2, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 };
    const encoder = new TextEncoder();
    let closed = false;
    return new Response(new ReadableStream({
        async start(controller) {
            const send = event => { if (!closed) controller.enqueue(encoder.encode(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`)); };
            send({ type: "message_start", message: { type: "message", id: `msg_${crypto.randomUUID()}`, role: "assistant", content: [],
                model: body.model, stop_reason: null, stop_sequence: null, usage } });
            for (const [index, block] of blocks.entries()) {
                const delta = value => send({ type: "content_block_delta", index, delta: value });
                if (block.type === "tool_use") {
                    send({ type: "content_block_start", index, content_block: { type: "tool_use", id: block.id, name: block.name, input: {} } });
                    delta({ type: "input_json_delta", partial_json: JSON.stringify(block.input) });
                } else {
                    const thinking = block.type === "thinking";
                    send({ type: "content_block_start", index, content_block: thinking ? { type: "thinking", thinking: "", signature: "" } : { type: "text", text: "" } });
                    for (const [position, word] of block[block.type].split(" ").entries()) {
                        const value = position ? ` ${word}` : word;
                        delta(thinking ? { type: "thinking_delta", thinking: value } : { type: "text_delta", text: value });
                        await Bun.sleep(WORD_MS);
                    }
                    if (thinking) delta({ type: "signature_delta", signature: "c3ludGhldGlj" });
                }
                send({ type: "content_block_stop", index });
            }
            send({ type: "message_delta", delta: { stop_reason: blocks.at(-1).type === "tool_use" ? "tool_use" : "end_turn", stop_sequence: null }, usage });
            send({ type: "message_stop" });
            if (!closed) controller.close();
            answered();
        },
        cancel() { closed = true; aborted.push({ name, step }); },
    }), { headers: { "content-type": "text/event-stream" } });
}

const model = Bun.serve({
    hostname: "127.0.0.1", port: 0, idleTimeout: 0,
    async fetch(request) {
        const path = new URL(request.url).pathname;
        if (path === "/accounts/thread-routes") return Response.json({ routes: {}, claude: ["subscription"], codex: ["subscription"] });
        if (path === "/v1/models") return Response.json({ data: [{ id: "claude-sonnet-5", line: "sonnet", lifecycle: "active",
            created_at: "2026-01-01T00:00:00Z", capabilities: { effort: { supported: true, medium: { supported: true } } } }], has_more: false });
        if (path.endsWith("/count_tokens")) return Response.json({ input_tokens: 32 });
        if (!path.endsWith("/messages")) return new Response("", { status: 404 });
        const body = await request.json();
        const name = caseOf(body.messages);
        const step = body.messages.filter(message => message.role === "assistant").length;
        if (!body.stream || !name || !body.tools?.length) return Response.json({ type: "message", id: `msg_${crypto.randomUUID()}`, role: "assistant",
            model: body.model, content: [{ type: "text", text: "ok" }], stop_reason: "end_turn", stop_sequence: null, usage: { input_tokens: 1, output_tokens: 1 } });
        const logged = { step, at: Date.now(), body: JSON.stringify(body.messages), answeredAt: null };
        if (logged.body.includes("This is a side question")) return reply(body, "side question", 0, () => {});
        requestsOf(name).push(logged);
        return reply(body, name, step, () => { logged.answeredAt = Date.now(); });
    },
});

const input = text => [{ type: "text", text, text_elements: [] }];
const seconds = ms => ms === undefined ? null : Math.round(ms / 10) / 100;

async function observer() {
    const client = await lab.connect();
    const events = [];
    client.ws.addEventListener("message", event => {
        const message = JSON.parse(String(event.data));
        if (message.method && message.params?.threadId) events.push({ at: Date.now(), ...message });
    });
    const call = async (method, params = {}) => {
        const response = await client.rpc(method, params);
        assert(!response.error, `${method} failed: ${JSON.stringify(response.error)}`);
        return response.result;
    };
    return { events, call, close: () => client.ws.close() };
}

async function history(client, threadId) {
    const turns = await client.call("thread/turns/list", { threadId, limit: 100, sortDirection: "asc" });
    const items = [];
    let cursor = null;
    do {
        const page = await client.call("thread/items/list", { threadId, limit: 100, cursor });
        items.push(...page.data);
        cursor = page.nextCursor ?? null;
    } while (cursor);
    return { turns: turns.data, items };
}

async function until(condition, limit, what) {
    const end = Date.now() + limit * 1000;
    while (Date.now() < end) {
        const value = await condition();
        if (value) return value;
        await Bun.sleep(20);
    }
    throw new Error(`Timed out waiting for ${what}`);
}

async function delivery(tool, body) {
    const results = JSON.parse(body).flatMap(message => Array.isArray(message.content) ? message.content : [])
        .filter(block => block.type === "tool_result" && block.tool_use_id === tool.id).map(block => JSON.stringify(block.content));
    if (results.length !== 1) return null;
    if (!/backgrounded by user|Async agent launched/.test(results[0])) {
        const saved = /Full output saved to: (\S+?)\\n/.exec(results[0])?.[1];
        return /-finished|reply1w39/.test(saved ? await readFile(saved, "utf8") : results[0]) ? "result" : null;
    }
    const notice = new RegExp(`<tool-use-id>${tool.id}</tool-use-id>(.*?)</task-notification>`).exec(body)?.[1];
    if (!notice?.includes("<status>completed</status>")) return null;
    if (tool.name === "Agent") return notice.includes("reply1w39") ? "moved" : null;
    const file = /<output-file>(.*?)<\/output-file>/.exec(notice)[1];
    return (await readFile(file, "utf8")).includes("-finished") ? "moved" : null;
}

const exists = async name => (await readFile(mark(name), "utf8").catch(() => "")).trim().length > 0;
const stamp = async name => Number(BigInt((await readFile(mark(name), "utf8")).trim()) / 1000000n);

async function run(client, name, spec) {
    const requests = requestsOf(name);
    const { thread } = await client.call("thread/start", { provider: "claude", model: "sonnet", cwd: work });
    const threadId = thread.id;
    await client.call("conversation/subscriptions/set", { threadIds: [threadId] });
    const events = () => client.events.filter(event => event.params.threadId === threadId);
    const { turn } = await client.call("turn/start", { threadId, input: input(`case=${name};`), model: "sonnet", effort: "medium", cwd: work,
        clientUserMessageId: crypto.randomUUID() });
    const first = spec.commands[0];
    if (spec.after === "tool") await until(() => events().some(event => event.method === "item/started" && !["userMessage", "reasoning"].includes(event.params.item.type)), 90, `${name} tool`);
    else if (spec.after) await until(() => requests.length > 0, 90, `${name} model request`);
    else await until(() => exists(`${first}.start`), 90, `${name} command`);
    const began = spec.after ? Date.now() : await stamp(`${first}.start`);
    const sendAt = began + (spec.endsAt === undefined ? spec.sendAt * 1000 : spec.endsAt * 1000 + spec.offset);
    await Bun.sleep(Math.max(0, sendAt - Date.now()));
    const steers = Array.from({ length: spec.steers ?? 1 }, (_, index) => ({ id: crypto.randomUUID(), text: `steer-${name}-${index};` }));
    const sent = Date.now();
    await Promise.all(steers.map(steer => spec.queue
        ? client.call("thread/queue/add", { threadId, input: input(steer.text), clientUserMessageId: steer.id })
        : client.call("turn/steer", { threadId, expectedTurnId: turn.id, input: input(steer.text), clientUserMessageId: steer.id })));
    const shown = steer => events().find(event => event.method === "item/completed" && event.params.item.type === "userMessage"
        && (event.params.item.clientId === steer.id || event.params.item.mergedClientIds?.includes(steer.id)));
    await until(() => steers.every(shown), 90, `${name} message to be taken`);
    const taken = Math.max(...steers.map(steer => shown(steer).at));
    const seen = await until(() => requests.find(request => steers.every(steer => request.body.includes(steer.text))), 30, `${name} model to read the message`);
    const next = await until(() => events().find(event => event.method === "item/agentMessage/delta" && event.at >= taken), 30, `${name} next words`);
    const deliveries = await until(async () => {
        const tools = toolLog.get(name);
        if (tools.length < spec.steps.flat().filter(block => block.type === "tool_use").length) return null;
        const states = await Promise.all(tools.map(async tool => {
            for (const request of requests.toReversed()) {
                const state = await delivery(tool, request.body);
                if (state) return state;
            }
        }));
        return states.every(Boolean) && states;
    }, 60, `${name} results to reach Claude`).catch(error => { throw new Error(`${error.message}: ${toolLog.get(name).length} tools in ${requests.length} requests at steps ${requests.map(request => request.step)}`); });
    const moved = deliveries.includes("moved");
    for (const entry of spec.commands) assert(await exists(`${entry}.end`), `${name}: ${entry} never finished`);
    await until(async () => {
        const latest = Math.max(events().at(-1).at, ...requests.map(request => request.answeredAt ?? Infinity));
        return Date.now() - latest > 2000 && !(await client.call("daemon/activeTurns")).activeTurns.some(active => active.threadId === threadId);
    }, 120, `${name} to go idle`);
    const recorded = await history(client, threadId);
    const visible = recorded.items.map(entry => ({ turnId: entry.turnId, ...entry.item }));
    const replies = visible.filter(item => item.type === "agentMessage").map(item => item.text);
    for (const text of replies) {
        const label = /^(\D+\d*?w|\D+)0 /.exec(text)?.[1];
        assert.equal(text, words(label), `${name}: a reply was cut`);
    }
    assert.equal(new Set(replies).size, replies.length, `${name}: a reply is duplicated`);
    for (const steer of steers) {
        const carrying = visible.filter(item => item.type === "userMessage" && JSON.stringify(item).includes(steer.text));
        assert.equal(carrying.length, 1, `${name}: ${steer.text} appears ${carrying.length} times in history`);
        if (!spec.endsTurn) assert.equal(carrying[0].turnId === turn.id, !spec.queue, `${name}: ${steer.text} ran in the wrong turn`);
    }
    for (const item of recorded.turns) assert.equal(item.status, "completed", `${name}: turn ended ${item.status}`);
    const completions = events().filter(event => event.method === "turn/completed").map(event => event.params.turn.id);
    assert.equal(new Set(completions).size, completions.length, `${name}: a turn completed twice`);
    if (spec.ordered) {
        const [end, start] = [await stamp(`${spec.ordered[0]}.end`), await stamp(`${spec.ordered[1]}.start`)];
        assert(start >= end, `${name}: the second command started before the first ended`);
    }
    if (!measure && spec.moves !== undefined) assert.equal(moved, spec.moves, `${name}: moved is ${moved}`);
    const tools = visible.filter(item => ["commandExecution", "mcpToolCall", "dynamicToolCall", "collabAgentToolCall"].includes(item.type))
        .map(item => `${item.type}:${item.status}`);
    return { name, moved, taken: seconds(taken - sent), modelRead: seconds(seen.at - sent), nextWords: seconds(next.at - sent),
        turns: recorded.turns.length, tools };
}

const mcpServer = `import sys, json, time
for line in sys.stdin:
    message = json.loads(line)
    method, result = message.get("method"), {}
    if method == "initialize":
        result = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "probe", "version": "1"}}
    elif method == "tools/list":
        result = {"tools": [{"name": "slow", "description": "Waits", "inputSchema": {"type": "object", "properties": {}}}]}
    elif method == "tools/call":
        time.sleep(10)
        result = {"content": [{"type": "text", "text": "slow-finished"}]}
    if "id" in message:
        print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
`;

let failed = false;
try {
    await Promise.all([mkdir(work), mkdir(lab.path(".claude"), { mode: 0o700 }),
        mkdir(join(lab.nativeDefault, "packages/standalone"), { recursive: true, mode: 0o700 })]);
    await symlink(join(lab.realHome, ".codex/packages/standalone/current"), join(lab.nativeDefault, "packages/standalone/current"));
    await lab.write(join(lab.nativeDefault, "config.toml"), 'cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n');
    await lab.write(lab.path("probe-mcp.py"), mcpServer);
    const servers = JSON.stringify({ mcpServers: { probe: { command: "python3", args: [lab.path("probe-mcp.py")] } } });
    await Promise.all([lab.write(lab.path(".claude/.claude.json"), servers), lab.write(lab.path(".claude.json"), servers)]);
    lab.router = startStubRouter({ url: `http://127.0.0.1:${model.port}`, key: "synthetic" });
    await lab.writeGatewayEnv(["RC_CLAUDE_ENABLED=true", `RC_CLAUDE_HOME=${lab.path(".claude")}`, `RC_CLAUDE_PATH=${claude}`]);
    await lab.start();
    const results = [];
    const waiting = [...selected];
    await Promise.all(Array.from({ length: 6 }, async () => {
        for (let next = waiting.shift(); next; next = waiting.shift()) {
            const client = await observer();
            results.push(await run(client, ...next).then(result => ({ ok: true, ...result }), error => ({ ok: false, name: next[0], error: error.message })));
            client.close();
            console.log(JSON.stringify(results.at(-1)));
        }
    }));
    assert.deepEqual(aborted, [], "Claude closed a model reply before its end");
    assert(results.every(result => result.ok), `Failed: ${results.filter(result => !result.ok).map(result => result.name).join(", ")}`);
    console.log(JSON.stringify({ cases: results.length, moved: results.filter(result => result.moved).length, repliesCut: aborted.length }));
} catch (error) {
    failed = true;
    console.error(String(error.stack ?? error).replaceAll(lab.token, "[redacted]"), lab.root, JSON.stringify(aborted));
} finally {
    try { await lab.stop(); } catch { failed = true; await lab.forceStop(); }
    if (await lab.hasNativeDaemon(lab.nativeDefault)) await lab.stopNativeDaemon(lab.nativeDefault);
    lab.router?.stop(true);
    model.stop(true);
    if (!failed) await lab.removeRoot();
}
process.exit(failed ? 1 : 0);
