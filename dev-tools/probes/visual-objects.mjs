import assert from "node:assert/strict";
import { copyFile, mkdir, readFile, symlink } from "node:fs/promises";
import { isAbsolute, join, resolve } from "node:path";
import { IsolatedGateway } from "./isolated-gateway.mjs";

const [binary] = process.argv.slice(2);
assert(binary && isAbsolute(binary), "Pass the absolute path of the candidate gateway executable");
const lab = await IsolatedGateway.create(binary);
const root = resolve(import.meta.dir, "../..");
let failures = 0;
const receipt = [];

async function turn(provider, thread, prompt, number) {
    const log = lab.path(`${provider}-${number}.jsonl`);
    const command = provider === "codex"
        ? ["turn", "--service-tier", "standard", "--prompt", prompt]
        : ["claude-turn", "--model", "sonnet", prompt];
    if (thread) command.push("--resume", thread);
    command.push("--cwd", lab.path("work"), "--purpose", "probe", "--timeout", "180", "--event-log", log);
    const child = Bun.spawn([join(root, "dev-tools/rc-gateway"), "--host", "127.0.0.1", "--port",
        String(lab.port), "--scheme", "ws", "--no-ssh-env", "--local-config", lab.path("no-app-config.json"),
        ...command], {
        cwd: root, env: { ...process.env, RC_CODEX_GATEWAY_AUTH_TOKEN: lab.token },
        stdout: "pipe", stderr: "pipe",
    });
    const [status, stderr] = await lab.within(Promise.all([
        child.exited, new Response(child.stderr).text(), new Response(child.stdout).text(),
    ]), 480_000, `${provider} turn ${number} timed out`).finally(async () => {
        if (child.exitCode === null) child.kill("SIGTERM");
        await child.exited;
    });
    assert.equal(status, 0, `${provider} turn ${number}: ${stderr.trim()}`);
    const events = (await readFile(log, "utf8")).trim().split("\n").map(JSON.parse);
    const identity = events.find(event => event.type === "turn.started");
    assert(identity?.thread_id && identity.turn_id, "turn did not report exact identity");
    return {
        events: events.filter(event => event.params?.threadId === identity.thread_id),
        threadId: identity.thread_id,
        turnId: identity.turn_id,
    };
}

function containsString(value, test) {
    if (typeof value === "string") return test(value);
    return !!value && typeof value === "object" && Object.values(value).some(child => containsString(child, test));
}

async function verify(provider) {
    const entry = { provider };
    receipt.push(entry);
    const client = await lab.connect();
    const call = async (method, params) => {
        const reply = await client.rpc(method, params);
        assert(!reply.error, `${method}: ${JSON.stringify(reply.error)}`);
        return reply.result;
    };
    const host = await call("host/info", {});
    assert.equal(host.visualState, true);
    const first = await turn(provider, undefined,
        "Make an inline HTML checklist visual for packing for a day trip. Let me tick each item, and keep the ticks saved between opens.",
        1);
    entry.threadId = first.threadId;
    const second = await turn(provider, first.threadId, "Make it more compact.", 2);
    const read = await call("thread/read", { threadId: first.threadId, includeTurns: true });
    const history = read.thread.turns;
    const publication = (id) => history.find(candidate => candidate.id === id)?.items.filter(item => item.rcVisual).at(-1);
    const one = publication(first.turnId);
    const two = publication(second.turnId);
    entry.title1 = one?.rcVisual.title ?? null;
    entry.title2 = two?.rcVisual.title ?? null;
    entry.keptTitle = !!one && one.rcVisual.title === two?.rcVisual.title;
    const isUpdate = text => /Updated .+ \(publication (?:[2-9]|[1-9][0-9]+) in this conversation\)/.test(text);
    entry.updatedResult = !!two && [two, ...second.events.map(event => event.params?.item)]
        .some(item => item?.id === two.id && containsString(item, isUpdate));
    const publishEvent = first.events.findIndex(event =>
        containsString(event, value => value === "publish_visual" || value === "mcp__remotecoder__publish_visual"));
    entry.skillRead = publishEvent > 0 && first.events.slice(0, publishEvent).some(event =>
        containsString(event, value => value.includes("skills/visuals/SKILL.md") ||
            value.includes("## Reading state yourself")));
    assert(one && two, "Both turns must publish a visual in history");
    for (const item of [one, two]) {
        const file = lab.path(`.remote-coder/visuals/${item.rcVisual.digest}.json`);
        assert((await readFile(file).catch(() => readFile(file.replace(/\.json$/, ".html")))).length > 0, "Published version is missing");
    }
    const params = { threadId: first.threadId, title: one.rcVisual.title };
    const json = '{"ticked":[1,3]}';
    const events = [];
    client.ws.addEventListener("message", event => {
        const message = JSON.parse(String(event.data));
        if (message.method === "visual/state/changed") events.push(message.params);
    });
    const written = await call("visual/state/write", { ...params, json });
    assert.deepEqual(await call("visual/state/read", params), written);
    assert.equal(written.json, json);
    await lab.waitFor(() => events.length > 0, 5);
    assert.deepEqual(events, [{ ...params, revision: written.revision }]);
    const fork = await call("thread/fork", { threadId: first.threadId });
    const inherited = await call("visual/state/read", { threadId: fork.thread.id, title: params.title });
    assert.equal(inherited.json, json);
    assert.equal(inherited.revision, written.revision);
    assert.notEqual(inherited.path, written.path);
    entry.stateRoundTrip = true;
    entry.forkCopied = true;
    assert(entry.keptTitle && entry.updatedResult && entry.skillRead, JSON.stringify(entry));
}

try {
    const values = Object.fromEntries((await readFile(join(lab.realHome, ".remote-coder/codex-gateway.env"), "utf8"))
        .split("\n").flatMap(line => {
            const match = line.match(/^(?:export\s+)?([A-Z_][A-Z_0-9]*)=(.*)$/);
            if (!match) return [];
            const raw = match[2].trim();
            return [[match[1], /^(["']).*\1$/.test(raw) ? raw.slice(1, -1) : raw]];
        }));
    const router = ["RC_CODEX_GATEWAY_ROUTER_URL", "RC_CODEX_GATEWAY_ROUTER_ACCOUNTS_URL", "RC_CODEX_GATEWAY_ROUTER_CODEX_ACCOUNT"];
    for (const key of [...router, "RC_CODEX_GATEWAY_ROUTER_KEY_FILE"]) assert(values[key], `Missing host router setting ${key}`);
    await copyFile(values.RC_CODEX_GATEWAY_ROUTER_KEY_FILE, lab.path("router-key"));
    await mkdir(join(lab.nativeDefault, "packages/standalone"), { recursive: true, mode: 0o700 });
    await symlink(join(lab.realHome, ".codex/packages/standalone/current"), join(lab.nativeDefault, "packages/standalone/current"));
    await lab.write(join(lab.nativeDefault, "config.toml"), 'cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n');
    await mkdir(lab.path(".claude"), { mode: 0o700 });
    await mkdir(lab.path("work"), { mode: 0o700 });
    const claude = values.RC_CLAUDE_PATH ?? join(lab.realHome, ".local/bin/claude");
    await lab.write(lab.path("gateway.env"), [
        "RC_CODEX_GATEWAY_BIND_HOST=127.0.0.1", `RC_CODEX_GATEWAY_PORT=${lab.port}`,
        `RC_CODEX_GATEWAY_AUTH_TOKEN=${lab.token}`, `RC_CODEX_GATEWAY_CODEX_PATH=${lab.codex}`,
        "RC_CODEX_GATEWAY_PUSH_BROKER_ENABLED=false", ...router.map(key => `${key}=${values[key]}`),
        `RC_CODEX_GATEWAY_ROUTER_KEY_FILE=${lab.path("router-key")}`,
        "RC_CLAUDE_ENABLED=true", `RC_CLAUDE_HOME=${lab.path(".claude")}`, `RC_CLAUDE_PATH=${claude}`,
        `CODEX_HOME=${lab.nativeDefault}`, "RUST_LOG=warn",
    ].join("\n") + "\n");
    await lab.start();
    await Promise.all(["codex", "claude"].map(async provider => {
        try { await verify(provider); }
        catch (error) {
            failures++;
            console.error(`${provider}: ${error.message}`.replaceAll(lab.token, "[redacted]"));
        }
    }));
} finally {
    try {
        await lab.stop();
        assert.equal(await lab.stopNativeDaemon(lab.nativeDefault), 0);
    } finally {
        await lab.forceStop();
        await lab.removeRoot();
    }
    console.log(JSON.stringify(receipt, null, 2));
}
process.exitCode = failures ? 1 : 0;
