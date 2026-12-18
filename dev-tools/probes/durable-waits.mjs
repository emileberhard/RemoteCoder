import assert from "node:assert/strict";
import { dirname, join } from "node:path";
import { readFile, writeFile } from "node:fs/promises";
import { setTimeout as delay } from "node:timers/promises";

export async function checkWaits({ lab, binary, observer, model, change, messages }) {
    const cwd = lab.path("work");
    const quote = value => "'" + value.replaceAll("'", "'\\''") + "'";
    const cli = "HOME=" + quote(lab.root) + " " + quote(binary) + " agent ";
    let client = await observer();
    const { thread } = await client.call("thread/start", { cwd, model: "rcjob-mock", modelProvider: "probe" });
    const threadId = thread.id;
    const history = async () => (await client.call("thread/items/list", { threadId, limit: 100, sortDirection: "desc" })).data;
    const items = async id => (await history()).filter(({ item }) => item.type === "userMessage" && item.content[0].text.includes(id));
    const state = async receipt => JSON.parse(await readFile(join(dirname(receipt.log), "wait.json"), "utf8"));
    const release = name => writeFile(join(cwd, name + ".go"), "go");
    const launch = async (name, code, hold = false) => {
        const job = "echo ran >> " + name + ".count; echo output; for i in $(seq 1 240); do if test -f " +
            name + ".go; then exit " + code + "; fi; sleep 0.25; done; exit 99";
        const command = cli + "wait -- /bin/sh -c " + quote(job) + " >" + name + ".receipt 2>&1";
        const marker = (hold ? "RCJOB_SPAWNHOLD:" : "RCJOB_SPAWN:") +
            Buffer.from(command).toString("base64url") + (hold ? "." + name : "");
        const { turn } = await client.call("turn/start", { threadId, input: [{type:"text", text:marker, text_elements:[]}] });
        const result = await lab.waitFor(async () => (await readFile(join(cwd, name + ".receipt"), "utf8")).trim(), 15);
        assert(result.includes("runnerPid"), result);
        const receipt = JSON.parse(result);
        assert.equal(receipt.wake.kind, "armed");
        await lab.waitFor(() => hold ? model.requests.some(r => r.name?.endsWith("." + name) && r.answered) :
            client.events.some(e => e.method === "turn/completed" && e.params.turn.id === turn.id), 15);
        return { receipt, turnId: turn.id };
    };
    const accepted = async receipt => {
        await lab.waitFor(async () => (await state(receipt)).wake.kind === "accepted", 25);
        const found = await lab.waitFor(async () => {
            const rows = await items(receipt.id);
            return rows.length && rows;
        }, 20);
        assert.equal(found.length, 1);
        assert.equal(found[0].item.rcInput?.agent?.sender.threadId, threadId);
        return found[0];
    };
    try {
        const { receipt } = await launch("offline", 7);
        const before = await state(receipt);
        await lab.stop();
        await release("offline");
        const result = Bun.file(join(dirname(receipt.log), "result.json"));
        for (let i = 0; i < 50 && !await result.exists(); i++) await delay(100);
        assert.equal(JSON.parse(await readFile(join(dirname(receipt.log), "result.json"), "utf8")).code, 7);
        assert.equal(await readFile(receipt.log, "utf8"), "output\n");
        await lab.start();
        client = await observer();
        const row = await accepted(receipt);
        assert(row.item.rcInput.agent.body.includes("exited 7"));
        await lab.waitFor(async () => (await history()).some(entry => entry.turnId === row.turnId && entry.item.text === "ack:other"), 15);
        await lab.stop();
        await writeFile(join(dirname(receipt.log), "wait.json"), JSON.stringify(before));
        await lab.start();
        client = await observer();
        await accepted(receipt);
        assert.equal(await readFile(join(cwd, "offline.count"), "utf8"), "ran\n");
        await client.call("thread/resume", { threadId, excludeTurns: true });
        const active = await launch("active", 0, true);
        await release("active");
        const steered = await accepted(active.receipt);
        assert.equal(steered.turnId, active.turnId);
        model.release("active");
        await lab.waitFor(() => client.events.some(e => e.method === "turn/completed" && e.params.turn.id === active.turnId), 20);
        const stopped = await launch("stopped", 0, true);
        await client.call("turn/interrupt", { threadId, turnId: stopped.turnId });
        model.release("stopped");
        await release("stopped");
        await lab.waitFor(async () => (await state(stopped.receipt)).result?.code === 0, 15);
        assert.equal((await state(stopped.receipt)).wake.kind, "cancelled");
        const switched = await launch("switched", 0);
        const header = await client.call("conversation/resolve", { threadId });
        await change(client, header, "claude", "sonnet", "medium", "subscription");
        await release("switched");
        await lab.waitFor(() => messages.some(body => body.includes(switched.receipt.id)), 30);
        await accepted(switched.receipt);
        assert.equal((await items(stopped.receipt.id)).length, 0);
        assert.equal((await items(receipt.id)).length, 1);
        console.log(JSON.stringify({ waits: ["offline exit 7", "idle response", "lost ack", "active steer", "Stop", "switched to Claude"] }));
    } finally {
        model.release("active");
        model.release("stopped");
        await Promise.all(["active", "switched", "offline", "stopped"].map(release));
    }
}
