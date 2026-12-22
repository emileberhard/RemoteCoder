import assert from "node:assert/strict";
import { mkdir, realpath } from "node:fs/promises";
import { installPackage, startModel, writeProviderConfig } from "./delegated-model.mjs";
import { IsolatedGateway, startStubRouter } from "./isolated-gateway.mjs";

const [binary, runtime, claude] = process.argv.slice(2);
assert(claude, "usage: existing-chat-models.mjs <candidate> <matched-runtime-package> <claude-executable>");

const EXTERNAL = "rcjob-mock";
const usage = { input_tokens: 32, output_tokens: 2, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 };
const routes = new Map();
const router = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
        const path = new URL(request.url).pathname;
        if (path === "/accounts/thread-routes") {
            if (request.method === "PUT") {
                const { thread_id, route } = await request.json();
                if (route) routes.set(thread_id, route);
                else routes.delete(thread_id);
            }
            return Response.json({
                routes: Object.fromEntries(routes),
                claude: ["subscription"],
                codex: ["subscription"],
                route_options: { claude: [{ id: "subscription", name: "Subscription" }], codex: [], gemini: [] },
            });
        }
        if (path === "/v1/models") {
            const effort = { supported: true, medium: { supported: true }, high: { supported: true } };
            return Response.json({
                data: [{ id: "claude-sonnet-5", line: "sonnet", lifecycle: "active", created_at: "2026-01-01T00:00:00Z", capabilities: { effort } }],
                has_more: false,
            });
        }
        if (path.endsWith("/count_tokens")) return Response.json({ input_tokens: 32 });
        if (!path.endsWith("/messages")) return new Response("", { status: 404 });
        const body = await request.json();
        const message = {
            type: "message", id: `msg_${crypto.randomUUID()}`, role: "assistant", content: [], model: body.model,
            stop_reason: null, stop_sequence: null, usage,
        };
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
        return new Response(events.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""), {
            headers: { "content-type": "text/event-stream" },
        });
    },
});
const model = startModel();
const lab = await IsolatedGateway.create(binary);
const work = lab.path("work");
const input = (text) => [{ type: "text", text, text_elements: [] }];

function session(client) {
    const events = [];
    client.ws.addEventListener("message", (event) => {
        const message = JSON.parse(String(event.data));
        if (message.method) events.push(message);
    });
    const call = async (method, params = {}) => {
        const response = await client.rpc(method, params);
        assert(!response.error, `${method} ${JSON.stringify(response.error)}`);
        return response.result;
    };
    const completed = async (turn) => {
        const event = await lab.waitFor(
            () => events.find((event) => event.method === "turn/completed" && event.params.turn.id === turn), 40);
        assert.equal(event.params.turn.status, "completed");
    };
    const start = async (thread, text, settings = {}) => {
        const { turn } = await call("turn/start", { threadId: thread, input: input(text), clientUserMessageId: crypto.randomUUID(), ...settings });
        await completed(turn.id);
    };
    const claudeChat = async () => {
        const { thread } = await call("thread/start", { provider: "claude", model: "sonnet", cwd: work });
        await call("conversation/subscriptions/set", { threadIds: [thread.id] });
        await start(thread.id, "opening", { model: "sonnet", effort: "medium", cwd: work });
        return thread.id;
    };
    const save = async (threadId, choice) => {
        const header = await call("conversation/resolve", { threadId });
        const { provider, model, effort } = { ...header.selection, ...choice };
        const saved = await call("conversation/settings/update", {
            threadId, requestId: crypto.randomUUID(), expectedRevision: header.revision,
            selection: { provider, model, effort, serviceTier: null, summary: null, ...("route" in choice ? { route: choice.route } : {}) },
        });
        assert.equal(saved.status, "saved");
        return saved.conversation;
    };
    const send = async (threadId, text) => {
        const { revision } = await call("conversation/resolve", { threadId });
        const inputId = crypto.randomUUID();
        await call("conversation/input/submit", { threadId, inputId, input: input(text), ifActive: "queue", expectedRevision: revision });
        const receipt = await lab.waitFor(async () => {
            const receipt = await call("conversation/input/read", { threadId, inputId });
            return !["claimed", "sending"].includes(receipt.disposition) && receipt;
        }, 40);
        assert.equal(receipt.disposition, "accepted", JSON.stringify(receipt));
        await completed(receipt.turnId);
    };
    return { call, start, claudeChat, save, send };
}

const listedRoute = async (thread) => {
    const response = await fetch(`${lab.base}/conversation/provider`, {
        headers: { authorization: `Bearer ${lab.token}` },
    });
    assert.equal(response.status, 200);
    return (await response.json()).routes[thread] ?? null;
};

async function switchToExternalModel() {
    const { claudeChat, save, send } = session(await lab.connect());
    const chat = await claudeChat();
    const chosen = await save(chat, { provider: "codex", model: EXTERNAL });
    assert.equal(chosen.selection.model, EXTERNAL);
    assert(!chosen.actions.includes("route"));
    await send(chat, "RCJOB_ECHO:switched");
    assert(model.requests.length > 0);
    const returned = await save(chat, { provider: "claude", model: "sonnet" });
    assert.equal(returned.selection.provider, "claude");
    await send(chat, "back again");
}

async function changeEffortOnExternalModel() {
    const { call, start, save, send } = session(await lab.connect());
    const { thread } = await call("thread/start", { model: EXTERNAL, cwd: work });
    await start(thread.id, "RCJOB_ECHO:started");
    const changed = await save(thread.id, { effort: "high" });
    assert.deepEqual([changed.selection.model, changed.selection.effort, changed.selection.route], [EXTERNAL, "high", null]);
    await send(thread.id, "RCJOB_ECHO:changed");
}

async function keepAndClearInferenceRoute() {
    const { call, claudeChat, save, send } = session(await lab.connect());
    const chat = await claudeChat();
    await call("conversation/settings/update", { threadId: chat, route: "subscription" });
    assert.equal(routes.get(chat), "subscription");
    const changed = await save(chat, { effort: "high" });
    assert.deepEqual([changed.switched, changed.selection.route], [true, "subscription"]);
    assert(changed.actions.includes("route"));
    await send(chat, "keeps its route");
    assert.equal(routes.get(chat), "subscription");
    assert.equal(await listedRoute(chat), "subscription");

    assert.deepEqual(await call("conversation/settings/update", { threadId: chat, route: null }), { status: "applied", route: null });
    assert.equal(await listedRoute(chat), null);
    await send(chat, "uses the default route");
    assert(!routes.has(chat));

    await call("conversation/settings/update", { threadId: chat, route: "subscription" });
    assert.equal((await save(chat, { effort: "medium", route: null })).selection.route, null);
    await send(chat, "an installed app cleared its route");
    assert(!routes.has(chat));
}

try {
    await Promise.all([mkdir(work), mkdir(lab.path(".claude")), installPackage(lab, await realpath(runtime))]);
    await writeProviderConfig(lab, model);
    lab.router = startStubRouter({ url: `http://127.0.0.1:${router.port}`, key: "synthetic" });
    await lab.writeGatewayEnv([
        "RC_CLAUDE_ENABLED=true",
        `RC_CLAUDE_HOME=${lab.path(".claude")}`,
        `RC_CLAUDE_PATH=${claude}`,
        `RC_CODEX_GATEWAY_EXTERNAL_PROVIDERS_FILE=${lab.path("external-providers.json")}`,
    ]);
    await lab.start();
    const scenarios = [switchToExternalModel, changeEffortOnExternalModel, keepAndClearInferenceRoute];
    const outcomes = await Promise.allSettled(scenarios.map((scenario) => scenario()));
    for (const [index, { name }] of scenarios.entries()) {
        const { status, reason } = outcomes[index];
        console.log(JSON.stringify({ scenario: name, status }));
        if (reason) {
            console.error(String(reason.stack ?? reason).replaceAll(lab.token, "[redacted]"));
            process.exitCode = 1;
        }
    }
} catch (error) {
    console.error(String(error.stack ?? error).replaceAll(lab.token, "[redacted]"));
    process.exitCode = 1;
} finally {
    await lab.stop();
    if (await lab.hasNativeDaemon(lab.nativeDefault)) await lab.stopNativeDaemon(lab.nativeDefault);
    await lab.router?.stop(true);
    await router.stop(true);
    await model.server.stop(true);
    if (process.exitCode) console.error(`kept ${lab.root}`);
    else await lab.removeRoot();
}
