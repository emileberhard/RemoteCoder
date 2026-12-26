import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdir, symlink } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { IsolatedGateway, startStubRouter } from "./isolated-gateway.mjs";
import { asks, startScriptedClaudeModel } from "./scripted-claude-model.mjs";

const [binary, model = "claude-sonnet-5"] = process.argv.slice(2);
assert(binary && isAbsolute(binary), "Pass the built gateway executable as an absolute path");

const scripted = startScriptedClaudeModel(model);
const lab = await IsolatedGateway.create(binary);
const session = lab.path("session");
const other = lab.path("other");
const receipt = {};
let client;
let threadId;
let failure;

function git(cwd, ...args) {
    const result = Bun.spawnSync(["git", "-C", cwd, ...args], { env: { ...lab.safeEnv, GIT_CONFIG_NOSYSTEM: "1" } });
    assert.equal(result.exitCode, 0, `git ${args.join(" ")}: ${result.stderr}`);
}

async function connect() {
    const connection = await lab.connect();
    const events = [];
    connection.ws.addEventListener("message", event => {
        const message = JSON.parse(String(event.data));
        if (message.method) events.push(message);
    });
    const call = async (method, params) => {
        const response = await connection.rpc(method, params);
        assert(!response.error, `${method} failed: ${JSON.stringify(response.error)}`);
        return response.result;
    };
    if (threadId) await call("conversation/subscriptions/set", { threadIds: [threadId] });
    return { ...connection, events, call };
}

const bash = command => ({ name: "Bash", input: { command } });
const agent = (steps, extra = {}) => ({
    name: "Agent",
    input: { description: "Probe", subagent_type: "general-purpose", prompt: asks(steps), run_in_background: false, ...extra },
});

async function start(steps) {
    const { turn } = await client.call("turn/start", {
        threadId, clientUserMessageId: randomUUID(), model, effort: "low", cwd: session,
        input: [{ type: "text", text: asks(steps) }],
    });
    return turn.id;
}

const ended = turnId => lab.waitFor(() => client.events.find(event =>
    event.method === "turn/completed" && event.params.turn?.id === turnId), 90);

async function expectEdits(name, turnId, expected) {
    let found;
    await lab.waitFor(async () => {
        const review = await client.call("edits/read", { threadId, turnId });
        const repository = file => review.checkouts[file.checkout] === session ? "session" : "other";
        const files = review.files.map(file =>
            `${file.path} in ${repository(file)} +${file.lines?.additions} -${file.lines?.deletions}`);
        found = { complete: review.complete, files: files.toSorted() };
        return files.length === expected.length;
    }, 20).catch(() => {});
    receipt[name] = found;
    assert.deepEqual(found, { complete: true, files: expected }, name);
}

async function resumedFile() {
    for (const folder of ["session", "other"]) if (await Bun.file(join(lab.path(folder), "i.txt")).exists()) return folder;
}

async function check(name, steps, expected) {
    const turnId = await start(steps);
    await ended(turnId);
    await expectEdits(name, turnId, expected);
}

try {
    await mkdir(lab.path(".claude"), { recursive: true, mode: 0o700 });
    await lab.write(lab.path(".claude/settings.json"), JSON.stringify({
        permissions: { additionalDirectories: [lab.root] },
        hooks: { PreToolUse: [{ matcher: "Bash", hooks: [{ type: "command", command: "! grep -q refused.txt || exit 2" }] }] },
    }));
    await mkdir(join(lab.nativeDefault, "packages/standalone"), { recursive: true, mode: 0o700 });
    await symlink(join(lab.realHome, ".codex/packages/standalone/current"), join(lab.nativeDefault, "packages/standalone/current"));
    await lab.write(join(lab.nativeDefault, "config.toml"), 'cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n');
    await lab.write(lab.path(".gitconfig"), "[user]\nname = Probe\nemail = probe@example.invalid\n");
    for (const folder of [session, other]) {
        await mkdir(folder);
        git(folder, "init", "-q", "-b", "main");
        git(folder, "commit", "-q", "--allow-empty", "-m", "initial");
    }
    lab.router = startStubRouter({ url: scripted.url, key: "probe" });
    await lab.writeGatewayEnv([
        "RC_CLAUDE_ENABLED=true",
        `RC_CLAUDE_HOME=${lab.path(".claude")}`,
        `RC_CLAUDE_PATH=${join(lab.realHome, ".local/bin/claude")}`,
    ]);
    await lab.start();
    client = await connect();
    threadId = (await client.call("thread/start", { provider: "claude", model, cwd: session })).thread.id;
    await client.call("conversation/subscriptions/set", { threadIds: [threadId] });

    await check("changed folder", [[bash("cd ../other")], [bash("echo one > a.txt")]], ["a.txt in other +1 -0"]);
    await check("removed worktree", [
        [bash("git worktree add -q -b side ../tree && cd ../tree")],
        [bash("echo two > b.txt && git add b.txt && git commit -qm side")],
        [bash("cd ../other && git merge -q --ff-only side && git worktree remove ../tree")],
    ], ["b.txt in other +1 -0"]);
    await check("parallel commands", [
        [bash("cd ../session"), bash("echo three > c.txt"), bash("cd ../other")],
        [bash("echo four > d.txt")],
    ], ["c.txt in session +1 -0", "d.txt in other +1 -0"]);
    await check("subagents", [
        [agent([[bash("echo five > e.txt")], [bash("cd ../session && echo six > f.txt")]])],
        [agent([[bash("echo seven > g.txt")]], { isolation: "worktree" })],
    ], ["e.txt in other +1 -0", "f.txt in session +1 -0", "g.txt in other +1 -0"]);
    await check("the user's own hook", [
        [bash("echo no > refused.txt")],
        [bash("echo yes > allowed.txt")],
    ], ["allowed.txt in other +1 -0"]);
    await check("background command", [
        [{ name: "Bash", input: { command: "sleep 2; echo later > j.txt", run_in_background: true } }],
        [bash("cd ../session && echo now > k.txt")],
    ], ["j.txt in other +1 -0", "k.txt in session +1 -0"]);
    await check("background agent after its turn", [
        [agent([[bash("sleep 2")], [bash("cd ../other && echo last > l.txt")]], { run_in_background: true })],
    ], []);
    await expectEdits("whole chat", undefined, [
        ...["a", "allowed", "b", "d", "e", "g", "j", "l"].map(name => `${name}.txt in other +1 -0`),
        ...["c", "f", "k"].map(name => `${name}.txt in session +1 -0`),
    ].toSorted());

    const restarted = await start([
        [bash("cd ../other")],
        [bash("echo eight > h.txt; sleep 60")],
        [bash("echo nine > i.txt")],
    ]);
    await lab.waitFor(() => Bun.file(join(other, "h.txt")).size > 0, 60);
    await lab.stop();
    await lab.start();
    client = await connect();
    await lab.waitFor(async () => {
        const active = await client.call("daemon/activeTurns", {});
        return active.coverage?.claude && !active.activeTurns.some(turn => turn.threadId === threadId)
            && await resumedFile();
    }, 90);
    await expectEdits("interrupted by a restart", restarted, ["h.txt in other +1 -0"]);
    const { thread } = await client.call("thread/read", { threadId, includeTurns: true });
    await expectEdits("resumed after the restart", thread.turns.at(-1).id, [`i.txt in ${await resumedFile()} +1 -0`]);
    assert(!/PostToolUse|work-reports/.test(JSON.stringify(thread)), "The callbacks reached the transcript");
    console.log(JSON.stringify(receipt, null, 1));
} catch (error) {
    failure = error;
    console.error(JSON.stringify({ error: String(error.stack), receipt, isolatedHome: lab.root }, null, 1));
} finally {
    await (failure ? lab.shutdown() : lab.dispose());
    scripted.stop();
}
process.exit(failure ? 1 : 0);
