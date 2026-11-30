import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { IsolatedGateway } from "./isolated-gateway.mjs";
import { completion, connect, neonRow, ok, opted, reply, turn } from "./antigravity-client.mjs";

const [binary, agy] = process.argv.slice(2);
assert(binary && agy, "usage: bun antigravity-quota.mjs <gateway-binary> <absolute-agy-binary>");
const record = (step, detail) => console.log(JSON.stringify({ step, at: new Date().toISOString(), ...detail }));
const sha256 = async path => createHash("sha256").update(await readFile(path)).digest("hex");
const readyOf = client => client.until(frame => frame.method === "daemon/ready", 30);
const pushes = client => client.frames.filter(frame => frame.method === "antigravity/status/changed");
const newest = quota => Math.max(0, ...(quota?.windows ?? []).map(window => window.observedAt ?? 0));
const windows = quota => (quota?.windows ?? []).map(({ id, usedPercent, resetsAt, observedAt }) => ({ id, usedPercent, resetsAt, observedAt }));

function processes() {
    return Bun.spawnSync(["ps", "-axo", "pid=,ppid=,command="]).stdout.toString().split("\n")
        .map(line => line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/)).filter(Boolean)
        .map(([, pid, ppid, command]) => ({ pid: Number(pid), ppid: Number(ppid), command }))
        .filter(entry => entry.command.includes(agy));
}

const usageReads = gateway => processes().filter(entry => entry.ppid === gateway && entry.command.includes("-p /usage"));

async function watchReads(lab, seconds) {
    const seen = new Set();
    const end = Date.now() + seconds * 1000;
    while (Date.now() < end) {
        for (const entry of usageReads(lab.child.pid)) seen.add(entry.pid);
        await Bun.sleep(100);
    }
    return [...seen];
}

const hashBefore = await sha256(agy);
const agyBefore = new Set(processes().map(entry => entry.pid));
const lab = await IsolatedGateway.create(binary);
let gateway;
try {
    await lab.writeGatewayEnv(["RC_CLAUDE_ENABLED=false", `RC_CLAUDE_HOME=${lab.path(".claude")}`, `RC_ANTIGRAVITY_BIN=${agy}`]);
    await lab.start();
    gateway = lab.child.pid;
    const client = await connect(lab, opted);
    const firstReady = await readyOf(client);
    record("connect", { readyAntigravity: firstReady?.params?.antigravity ?? null });
    assert(firstReady?.params?.antigravity, "daemon/ready carried no Antigravity snapshot");

    const startup = firstReady.params.antigravity.quota?.windows || firstReady.params.antigravity.quota?.error
        ? firstReady.params.antigravity
        : (await client.until(frame => frame.method === "antigravity/status/changed", 300)).params;
    record("startup-read", { source: startup === firstReady.params.antigravity ? "ready" : "push",
        quota: { windows: windows(startup.quota), error: startup.quota.error } });
    assert(startup.quota.windows?.length, `the startup read failed: ${startup.quota.error}`);

    const pushesBefore = pushes(client).length;
    const quick = ok(await client.rpc("antigravity/quota/refresh"));
    const quickReads = await watchReads(lab, 15);
    record("refresh-inside-floor", { readsStarted: quickReads.length, pushes: pushes(client).length - pushesBefore,
        sameQuota: JSON.stringify(quick.quota) === JSON.stringify(startup.quota) });
    assert.equal(quickReads.length, 0, "a refresh inside 60 s started a read");
    assert.equal(pushes(client).length, pushesBefore, "a refresh inside 60 s pushed a new status");
    assert.deepEqual(quick.quota, startup.quota);

    await Bun.sleep(Math.max(0, newest(startup.quota) * 1000 + 62000 - Date.now()));
    assert.equal(pushes(client).length, pushesBefore, "a refresh inside 60 s pushed a status before the floor passed");
    const refreshed = ok(await client.rpc("antigravity/quota/refresh"));
    const refreshReads = await watchReads(lab, 3);
    const refreshPush = await client.until(frame => frame.method === "antigravity/status/changed"
        && newest(frame.params.quota) > newest(startup.quota), 120);
    record("refresh-after-floor", { replyObservedAt: newest(refreshed.quota), readsSeen: refreshReads.length,
        quota: { windows: windows(refreshPush.params.quota), error: refreshPush.params.quota.error } });
    assert(refreshPush.params.quota.windows?.length, `the refresh read failed: ${refreshPush.params.quota.error}`);

    const row = await neonRow(client);
    const thread = ok(await client.rpc("thread/start", { provider: "antigravity", model: row.id, cwd: lab.root })).thread.id;
    const pong = await turn(client, thread, "Reply with exactly one lowercase word: pong");
    const done = await client.until(completion(thread, pong));
    const turnEnded = Date.now();
    record("turn", { status: done.params.turn.status, reply: reply(client.frames, thread, pong).trim() });
    assert.equal(done.params.turn.status, "completed");

    const activityPush = await client.until(frame => frame.method === "antigravity/status/changed"
        && newest(frame.params.quota) > newest(refreshPush.params.quota), 17 * 60);
    record("activity-push", { secondsAfterTurn: Math.round((Date.now() - turnEnded) / 1000),
        quota: { windows: windows(activityPush.params.quota), error: activityPush.params.quota.error } });
    assert(activityPush.params.quota.windows?.length, `the activity read failed: ${activityPush.params.quota.error}`);

    const reconnected = await connect(lab, opted);
    const ready = await readyOf(reconnected);
    record("ready-snapshot", { antigravity: ready?.params?.antigravity });
    assert.deepEqual(ready?.params?.antigravity?.quota, activityPush.params.quota);

    const legacy = await connect(lab);
    const legacyReady = await readyOf(legacy);
    assert(!("antigravity" in (legacyReady?.params ?? {})), "an old client received the Antigravity snapshot");
    const legacyRefresh = await legacy.rpc("antigravity/quota/refresh");
    assert(legacyRefresh.error, "an old client reached the quota refresh");
    record("old-client", { readyHasAntigravity: false, refreshRefused: legacyRefresh.error.message });
} finally {
    await lab.stop().catch(() => lab.forceStop());
    const leftovers = processes().filter(entry => !agyBefore.has(entry.pid) && (entry.ppid === gateway || entry.ppid === 1));
    const hashAfter = await sha256(agy);
    record("cleanup", { leftoverAgyProcesses: leftovers.length, binaryUnchanged: hashAfter === hashBefore, sha256: hashAfter });
    await lab.removeRoot();
    assert.equal(leftovers.length, 0, `agy processes remained: ${JSON.stringify(leftovers)}`);
    assert.equal(hashAfter, hashBefore, "the pinned agy binary changed");
}
console.log(JSON.stringify({ passed: true }));
