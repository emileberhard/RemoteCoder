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
const newest = quota => Math.max(0, ...(quota?.windows ?? []).map(window => window.observedAt ?? 0));
const windows = quota => (quota?.windows ?? []).map(({ id, usedPercent, resetsAt, observedAt }) => ({ id, usedPercent, resetsAt, observedAt }));

function processes() {
    return Bun.spawnSync(["ps", "-axo", "pid=,ppid=,command="]).stdout.toString().split("\n")
        .map(line => line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/)).filter(Boolean)
        .map(([, pid, ppid, command]) => ({ pid: Number(pid), ppid: Number(ppid), command }))
        .filter(entry => entry.command.includes(agy));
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

    const refreshed = ok(await client.rpc("antigravity/quota/refresh"));
    assert(refreshed.quota.revision > startup.quota.revision, "manual refresh reused the startup reading");
    assert(refreshed.quota.windows?.length && !refreshed.quota.error, "manual refresh failed");
    const refreshPush = await client.until(frame => frame.method === "antigravity/status/changed"
        && frame.params.quota.revision === refreshed.quota.revision, 120);
    assert.deepEqual(refreshPush.params.quota, refreshed.quota);
    record("refresh-inside-floor", { replyObservedAt: newest(refreshed.quota), windows: windows(refreshed.quota) });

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
