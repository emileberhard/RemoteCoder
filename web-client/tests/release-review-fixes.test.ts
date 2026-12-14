import { afterEach, expect, test } from "bun:test";
import { RpcError } from "../src/gateway";
import type { QueuedSubmission } from "../src/protocol/generated/v2/QueuedSubmission";
import { userMessageText } from "../src/workspace/user-message-text";
import { encodeVisualContext, type VisualPin } from "../src/workspace/visual-context";
import { activity, cleanupWorkspaces, deferred, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const version = "c".repeat(64);
const pin: VisualPin = { title: "Plan", version, label: "Total", selector: "#total" };
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
const notRunning = () =>
  new RpcError("no active turn to steer", -32600, {
    kind: "turnNotRunning",
    threadId: "shared",
    turnId: "active",
  });
const sentText = (calls: { method: string; params: Record<string, unknown> }[], method: string) =>
  (calls.find((call) => call.method === method)?.params.input as { text: string }[] | undefined)?.[0]?.text;

async function running() {
  const result = await setup(["mini"], new MemoryStorage());
  const state = { running: "active" as string | null, queue: [] as QueuedSubmission[] };
  result.harness.handler = (method, params) => {
    if (method === "daemon/activeTurns")
      return {
        ...activity(),
        activeTurns: state.running ? [{ threadId: "shared", turnId: state.running }] : [],
      };
    if (method === "turn/steer") return { turnId: params.expectedTurnId };
    if (method === "thread/queue/list") return { data: state.queue, nextCursor: null };
    if (method === "turn/interrupt") state.running = null;
    return undefined;
  };
  await result.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  return { ...result, state };
}

test("an uncertain override send never marks or clears the composer draft", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.handler = (method) =>
    method === "turn/start" ? Promise.reject(new Error("socket closed")) : undefined;
  workspace.updateDraft({ model: "test-model", text: "Still composing" });
  await expect(workspace.send("send", "Answer to the question")).rejects.toThrow("socket closed");
  expect(workspace.draft.uncertain).toBeUndefined();
  const clientId = harness.calls.find((call) => call.method === "turn/start")?.params.clientUserMessageId;
  harness.emit("item/completed", {
    threadId: "shared",
    turnId: "answered",
    item: {
      type: "userMessage",
      id: "u",
      clientId,
      content: [{ type: "text", text: "Answer to the question" }],
    },
  });
  expect(workspace.draft.text).toBe("Still composing");
  expect(workspace.draft.uncertain).toBeUndefined();
});

test("continuing after Stop resends a discarded pin-only steer with its pins", async () => {
  const { workspace, harness } = await running();
  expect(await workspace.storesVisualState("mini")).toBe(true);
  workspace.updateDraft({ model: "test-model", text: "", visualPins: [pin] });
  await workspace.send();
  harness.calls = [];
  await workspace.interrupt();
  await settle();
  const message = userMessageText(sentText(harness.calls, "turn/start") ?? "");
  expect(message.visualContexts).toMatchObject([
    { title: "Plan", pins: [{ label: "Total", selector: "#total" }] },
  ]);
});

test("a late steer falls back to a turn only while the captured draft is unchanged", async () => {
  const { workspace, harness, state } = await running();
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "turn/steer") {
      state.running = null;
      workspace.updateDraft({ text: "Newer edit" });
      return Promise.reject(notRunning());
    }
    return previous?.(method, params);
  };
  workspace.updateDraft({ model: "test-model", text: "Original steer" });
  await expect(workspace.send()).rejects.toThrow("no active turn to steer");
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
  expect(workspace.draft.text).toBe("Newer edit");
});

test("switching conversations while pins resolve the visual capability sends nothing", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const gate = deferred<void>();
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "host/info"
      ? gate.promise.then(() => ({ homeDirectory: "/home/fixture", visualState: true }))
      : previous?.(method, params);
  workspace.updateDraft({ model: "test-model", text: "Look", visualPins: [pin] });
  const sending = workspace.send();
  workspace.newConversation();
  gate.resolve();
  await expect(sending).rejects.toThrow("The conversation changed before sending");
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
});

test("editing a queued message restores its pins with its text", async () => {
  const { workspace, harness, state } = await running();
  const context = encodeVisualContext({
    title: "Plan",
    version,
    open: false,
    sent: false,
    pins: [{ n: 1, label: "Total", selector: "#total" }],
    errors: [],
  });
  state.queue = [
    {
      id: "q1",
      clientUserMessageId: "c1",
      input: [{ type: "text", text: `Queued words\n\n${context}`, text_elements: [] }],
    },
  ];
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "thread/queue/delete") {
      state.queue = [];
      return { deleted: true };
    }
    return previous?.(method, params);
  };
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const entry = state.queue[0];
  if (!entry) throw new Error("Missing queued entry");
  await workspace.editQueued(entry);
  expect(workspace.draft.text).toBe("Queued words");
  expect(workspace.draft.visualPins).toEqual([pin]);
});
