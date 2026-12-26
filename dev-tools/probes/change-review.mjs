import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { installPackage, startModel, writeProviderConfig } from "./delegated-model.mjs";
import { IsolatedGateway } from "./isolated-gateway.mjs";

const [binary, runtimePackage] = process.argv.slice(2);
assert(binary && isAbsolute(binary), "Pass the built gateway executable as an absolute path");
assert(runtimePackage && isAbsolute(runtimePackage), "Pass the matched Codex runtime package directory");

const model = startModel();
const lab = await IsolatedGateway.create(binary);
const receipt = {};

function git(cwd, ...args) {
    const result = Bun.spawnSync(["git", "-C", cwd, ...args], {
        env: { ...lab.safeEnv, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" },
    });
    assert.equal(result.exitCode, 0, `git ${args.join(" ")}: ${result.stderr}`);
}

async function repository(name, files) {
    const root = lab.path(name);
    await mkdir(root, { recursive: true });
    git(root, "init", "-q", "-b", "main");
    git(root, "config", "user.email", "probe@example.invalid");
    git(root, "config", "user.name", "Probe");
    await Promise.all(files.map(([path, content]) => Bun.write(join(root, path), content)));
    git(root, "add", "-A");
    git(root, "commit", "-q", "-m", "initial");
    return root;
}

const ok = (reply, what) => {
    assert(!reply.error, `${what} failed: ${JSON.stringify(reply.error)}`);
    return reply.result;
};

const lines = (patch, marker) => patch.split("\n").filter(line => line.startsWith(marker)).length;

async function follow() {
    const client = await lab.connect();
    const events = [];
    client.ws.addEventListener("message", event => {
        const message = JSON.parse(String(event.data));
        if (/^(edits|item|turn)\//.test(message.method ?? "")) {
            events.push({ ...message, at: performance.now() });
        }
    });
    return { ...client, events, edits: () => events.filter(event => event.method === "edits/updated") };
}

async function chat(client, cwd) {
    const { thread } = ok(await client.rpc("thread/start", { cwd, model: "rcjob-mock", modelProvider: "probe",
        sandbox: "danger-full-access", approvalPolicy: "never" }), "thread/start");
    return thread.id;
}

async function run(client, threadId, command) {
    const text = `RCJOB_SPAWN:${Buffer.from(command).toString("base64url")}`;
    const { turn } = ok(await client.rpc("turn/start", { threadId, clientUserMessageId: randomUUID(),
        input: [{ type: "text", text, text_elements: [] }] }), "turn/start");
    const ended = await lab.waitFor(async () => {
        const { data } = ok(await client.rpc("thread/turns/list",
            { threadId, limit: 3, sortDirection: "desc", itemsView: "full" }), "thread/turns/list");
        return data.find(entry => entry.id === turn.id && entry.status !== "inProgress");
    }, 60);
    const work = ended.items.find(item => item.type === "commandExecution");
    assert.equal(work?.exitCode, 0, JSON.stringify(ended));
    return { turnId: turn.id };
}

async function turnMs(client, turnId) {
    const moment = method => lab.waitFor(() => client.events.find(event =>
        event.method === method && event.params.turn?.id === turnId)?.at, 20);
    return Math.round(await moment("turn/completed") - await moment("turn/started"));
}

const recorded = (client, turnId, count) => lab.waitFor(() =>
    client.edits().map(event => event.params.edits).findLast(edits => edits.turnId === turnId && edits.files.length === count), 20);

try {
    await installPackage(lab, runtimePackage);
    await writeProviderConfig(lab, model);
    await lab.writeGatewayEnv([`RC_CODEX_GATEWAY_EXTERNAL_PROVIDERS_FILE=${lab.path("external-providers.json")}`]);
    const small = await repository("small", [["app.swift", "let a = 1\nlet b = 2\n"], ["old.txt", "old\n"]]);
    const large = await repository("large", Array.from({ length: 12_000 },
        (_, index) => [`d${index % 120}/f${index}.txt`, `${index}\n`]));
    await writeFile(join(small, "mine.txt"), "someone else's unfinished work\n");
    await lab.start();
    await lab.waitFor(async () => {
        const client = await lab.connect();
        try { return !(await client.rpc("thread/list", { limit: 1 })).error; } finally { client.ws.close(); }
    }, 120);

    const viewer = await follow();
    const elsewhere = await follow();
    const threadId = await chat(viewer, small);
    const other = await chat(elsewhere, small);
    for (const [client, ids] of [[viewer, [threadId]], [elsewhere, [other]]]) {
        ok(await client.rpc("conversation/subscriptions/set",
            { threadIds: ids, cursors: [] }), "conversation/subscriptions/set");
    }

    const script = "printf 'let a = 1\\nlet b = 3\\n' > app.swift && rm old.txt && printf '# New\\n' > 'new file.md'";
    const edited = await run(viewer, threadId, script);
    const live = await recorded(viewer, edited.turnId, 3);
    assert.deepEqual(live.files.map(file => [file.path, file.kind, file.lines]), [
        ["app.swift", "edited", { additions: 1, deletions: 1 }],
        ["new file.md", "added", { additions: 1, deletions: 0 }],
        ["old.txt", "deleted", { additions: 0, deletions: 1 }],
    ]);
    assert.deepEqual([live.complete, live.checkouts, live.unlistedFiles], [true, [small], 0]);
    assert(!JSON.stringify(live).includes("let b"), "The live record carries file contents");

    const page = ok(await viewer.rpc("thread/items/list", { threadId, limit: 50 }), "thread/items/list");
    const carried = page.data.filter(entry => entry.rcTurnEdits);
    assert.deepEqual(carried.map(entry => entry.rcTurnEdits), [live], "History and live updates disagree");

    const committed = await run(viewer, threadId, "git add -A . ':!mine.txt' && git commit -qm change");
    const undone = await run(viewer, threadId, "git revert --no-edit HEAD -q 2>/dev/null || git revert --no-edit HEAD");
    const reverted = await recorded(viewer, undone.turnId, 3);
    assert.deepEqual(reverted.files.map(file => file.kind), ["edited", "deleted", "added"]);

    const read = async turnId => ok(await viewer.rpc("edits/read", { threadId, turnId }), "edits/read");
    const first = await read(edited.turnId);
    assert.deepEqual(first.files.map(file => [file.path, lines(file.patch, "+"), lines(file.patch, "-")]),
        [["app.swift", 1, 1], ["new file.md", 1, 0], ["old.txt", 0, 1]]);
    assert.equal(first.files[0].patch, "@@ -1,2 +1,2 @@\n let a = 1\n-let b = 2\n+let b = 3\n");
    assert.deepEqual((await read(committed.turnId)).files, [], "Committing earlier work counted again");
    assert.deepEqual((await read()).files, [], "A reverted change stayed in the whole chat");

    assert.equal(elsewhere.edits().length, 0, "A client that follows another chat was woken");
    for (const method of ["changes/read", "changes/summary", "changes/turn", "changes/checkouts"]) {
        assert.equal((await viewer.rpc(method, { threadId, directory: small })).error?.code, -32601, method);
    }

    const plain = lab.path("plain");
    await mkdir(plain);
    const timed = { plain: [], large: [] };
    const chats = { plain: await chat(viewer, plain), large: await chat(viewer, large) };
    ok(await viewer.rpc("conversation/subscriptions/set", { threadIds: Object.values(chats), cursors: [] }), "conversation/subscriptions/set");
    for (let index = 0; index < 8; index++) {
        for (const name of ["plain", "large"]) {
            const { turnId } = await run(viewer, chats[name], `echo ${index} > touched-${index}.txt`);
            timed[name].push(await turnMs(viewer, turnId));
        }
    }
    const median = values => values.toSorted((left, right) => left - right)[Math.floor(values.length / 2)];
    receipt.turnMs = Object.fromEntries(Object.entries(timed).map(([name, values]) =>
        [name, { fastest: Math.min(...values), median: median(values), slowest: Math.max(...values) }]));
    assert(receipt.turnMs.plain.fastest > 0);
    assert(receipt.turnMs.large.fastest <= receipt.turnMs.plain.fastest + 50, `Checking a checkout delayed commands: ${JSON.stringify(timed)}`);

    const before = viewer.edits().length;
    const busy = await run(viewer, chats.large,
        "for i in 1 2 3 4 5 6 7 8 9 10; do echo $i > busy-$i.txt; sleep 0.1; done");
    await recorded(viewer, busy.turnId, 10);
    receipt.busyTurnUpdates = viewer.edits().length - before;
    receipt.updates = viewer.edits().length;
    console.log(JSON.stringify(receipt, null, 1));
} catch (error) {
    console.error(`Retained isolated evidence: ${lab.root}`);
    await lab.shutdown().finally(() => model.server.stop(true));
    throw error;
}
await lab.dispose().finally(() => model.server.stop(true));
