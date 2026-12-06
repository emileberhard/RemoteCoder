import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

export const opted = { "X-RemoteCoder-Agent-Providers": "antigravity" };

export async function connect(lab, headers = {}) {
    const ws = new WebSocket(lab.base.replace("http:", "ws:") + "/ws", {
        headers: { Authorization: `Bearer ${lab.token}`, ...headers },
    });
    const frames = [];
    const pending = new Map();
    const waiters = new Set();
    let next = 0;
    ws.onmessage = event => {
        const message = JSON.parse(String(event.data));
        frames.push(message);
        const waiter = pending.get(message.id);
        if (waiter && message.method === undefined) {
            pending.delete(message.id);
            waiter(message);
        }
        for (const check of waiters) check();
    };
    await new Promise((resolve, reject) => {
        ws.onopen = resolve;
        ws.onerror = () => reject(new Error("WebSocket did not open"));
    });
    const rpc = (method, params = {}) => new Promise((resolve, reject) => {
        const id = ++next;
        const timer = setTimeout(() => { pending.delete(id); reject(new Error(`${method} timed out`)); }, 120000);
        pending.set(id, message => { clearTimeout(timer); resolve(message); });
        ws.send(JSON.stringify({ id, method, params }));
    });
    const until = (predicate, seconds = 180) => new Promise((resolve, reject) => {
        const check = () => {
            const found = frames.find(predicate);
            if (found) { waiters.delete(check); clearTimeout(timer); resolve(found); }
        };
        const timer = setTimeout(() => { waiters.delete(check); reject(new Error("Expected frame did not arrive")); }, seconds * 1000);
        waiters.add(check);
        check();
    });
    const init = await rpc("initialize", { clientInfo: { name: "provider_acceptance", title: "Provider acceptance", version: "1" },
        capabilities: { experimentalApi: true } });
    assert(!init.error, "initialize failed");
    ws.send(JSON.stringify({ method: "initialized", params: {} }));
    const client = { ws, rpc, until, frames, close: () => ws.close() };
    lab.clients.add(client);
    return client;
}

export const ok = response => {
    assert(!response.error, JSON.stringify(response.error));
    return response.result;
};
export const completion = (thread, turn) => frame => frame.method === "turn/completed"
    && frame.params?.threadId === thread && frame.params?.turn?.id === turn;
export const reply = (frames, thread, turn) => frames
    .filter(frame => frame.method === "item/agentMessage/delta" && frame.params?.threadId === thread && frame.params?.turnId === turn)
    .map(frame => frame.params.delta).join("");

export async function turn(client, thread, text) {
    const started = ok(await client.rpc("turn/start", {
        threadId: thread, clientUserMessageId: randomUUID(), input: [{ type: "text", text, text_elements: [] }],
    }));
    return started.turn.id;
}

export async function neonRow(client) {
    for (let attempt = 0; attempt < 60; attempt += 1) {
        const listing = ok(await client.rpc("model/list", { includeHidden: true }));
        const row = listing.data.find(model => model.agentProvider === "antigravity");
        if (row) return row;
        await Bun.sleep(2000);
    }
    throw new Error("The Neon row never appeared");
}

export function history(client, threadId) {
    return client.rpc("thread/read", { threadId, includeTurns: true }).then(ok).then(result => result.thread);
}

export async function assertForksSwept(lab, threadId) {
    const saved = lab.path(`.remote-coder/antigravity/threads/${threadId}.json`);
    const sidecar = Bun.file(lab.path(`.remote-coder/antigravity/native-forks/${threadId}.json`));
    const store = lab.path(`.gemini/remotecoder/${threadId}`);
    const ls = async directory => {
        try {
            return await (await import("node:fs/promises")).readdir(`${store}/${directory}`);
        } catch (error) {
            if (error.code !== "ENOENT") throw error;
            return [];
        }
    };
    await lab.waitFor(async () => {
        const { sessionId } = await Bun.file(saved).json();
        if (await sidecar.exists() && (await sidecar.json()).discard.length !== 0) return false;
        const [conversations, brains, annotations] = await Promise.all(["conversations", "brain", "annotations"].map(ls));
        return conversations.every(name => [".db", ".db-wal", ".db-shm"].some(ext => name === sessionId + ext))
            && brains.every(name => name === sessionId)
            && annotations.every(name => name === sessionId + ".pbtxt");
    }, 30);
}
