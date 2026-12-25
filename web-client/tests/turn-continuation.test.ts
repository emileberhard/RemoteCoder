import { afterEach, expect, test } from "bun:test";
import { RpcError } from "../src/gateway";
import type { QueuedSubmission } from "../src/protocol/generated/v2/QueuedSubmission";
import { userMessageText } from "../src/workspace/user-message-text";
import { activity, cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const notRunning = () =>
  new RpcError("no active turn to steer", -32600, {
    kind: "turnNotRunning",
    threadId: "shared",
    turnId: "active",
  });
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

async function runningConversation() {
  const result = await setup();
  const state = { running: "active" as string | null, queue: [] as QueuedSubmission[] };
  result.harness.handler = (method, params) => {
    if (method === "daemon/activeTurns")
      return {
        ...activity(),
        activeTurns: state.running ? [{ threadId: "shared", turnId: state.running }] : [],
      };
    if (method === "turn/steer") return { turnId: params.expectedTurnId };
    if (method === "thread/queue/list") return { data: state.queue, nextCursor: null };
    if (method === "thread/queue/start") {
      state.queue = state.queue.filter((entry) => entry.id !== params.queuedSubmissionId);
      state.running = "queued-turn";
      return { turn: { id: "queued-turn" } };
    }
    return undefined;
  };
  await result.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  return { ...result, state };
}

test("an expired steer stays editable once activity is idle and never starts a reply", async () => {
  const { workspace, harness, state } = await runningConversation();
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "turn/steer") {
      state.running = null;
      workspace.updateDraft({ text: "Newer edit" });
      return Promise.reject(notRunning());
    }
    return previous?.(method, params);
  };
  workspace.updateDraft({ model: "test-model", text: "Just as it ended" });
  await expect(workspace.send()).rejects.toThrow("no active turn to steer");
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
  expect(workspace.selectedConversation?.activeTurnId).toBeNull();
  expect(workspace.selectedConversation?.rows.filter((row) => row.delivery)).toHaveLength(0);
  expect(workspace.draft.text).toBe("Just as it ended\nNewer edit");
});

test("a turnNotRunning steer fails when activity still reports the turn", async () => {
  const { workspace, harness } = await runningConversation();
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "turn/steer" ? Promise.reject(notRunning()) : previous?.(method, params);
  workspace.updateDraft({ model: "test-model", text: "Contradictory" });
  await expect(workspace.send()).rejects.toThrow("no active turn to steer");
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
});

test("after a stop, steers the stopped turn never consumed continue as one new turn", async () => {
  const { workspace, harness, state } = await runningConversation();
  workspace.updateDraft({ model: "test-model", text: "First steer" });
  await workspace.send();
  workspace.updateDraft({ text: "Second steer" });
  await workspace.send();
  harness.calls = [];
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "turn/interrupt") state.running = null;
    return previous?.(method, params);
  };
  await workspace.interrupt();
  await settle();
  const start = harness.calls.find((call) => call.method === "turn/start");
  expect(start?.params.input).toMatchObject([{ text: "First steer\nSecond steer" }]);
  expect(workspace.selectedConversation?.rows.filter((row) => row.steer)).toHaveLength(0);
});

test("Stop never resends a steer already combined into a delivered message", async () => {
  const { workspace, harness, state } = await runningConversation();
  for (const text of ["First", "Second"]) {
    workspace.updateDraft({ text });
    await workspace.send();
  }
  const [first, second] = harness.calls
    .filter((call) => call.method === "turn/steer")
    .map((call) => call.params.clientUserMessageId);
  const item = {
    type: "userMessage",
    id: second,
    clientId: second,
    mergedClientIds: [first],
    content: [{ type: "text", text: "First\nSecond" }],
  };
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "turn/interrupt") state.running = null;
    if (method === "thread/items/list") return { data: [{ turnId: "active", item, isComplete: true }] };
    return previous?.(method, params);
  };
  await workspace.interrupt();
  await new Promise<void>((done) => setImmediate(done));
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
  expect(workspace.selectedConversation?.rows.map((row) => row.entry.item)).toMatchObject([
    { content: [{ text: "First\nSecond" }] },
  ]);
});

test("continuing after Stop resends a discarded pin-only steer with its pins", async () => {
  const { workspace, harness, state } = await runningConversation();
  workspace.updateDraft({
    model: "test-model",
    text: "",
    visualPins: [{ title: "Plan", version: "c".repeat(64), label: "Total", selector: "#total" }],
  });
  await workspace.send();
  harness.calls = [];
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "turn/interrupt") state.running = null;
    return previous?.(method, params);
  };
  await workspace.interrupt();
  await settle();
  const start = harness.calls.find((call) => call.method === "turn/start");
  const input = start?.params.input as { text: string }[] | undefined;
  expect(userMessageText(input?.[0]?.text ?? "").visualContexts).toMatchObject([
    { title: "Plan", pins: [{ label: "Total", selector: "#total" }] },
  ]);
});

test("after a stop with no discarded steers, the first queued message starts", async () => {
  const { workspace, harness, state } = await runningConversation();
  state.queue = [
    { id: "q1", clientUserMessageId: "c1", input: [{ type: "text", text: "Queued", text_elements: [] }] },
    { id: "q2", clientUserMessageId: "c2", input: [{ type: "text", text: "Later", text_elements: [] }] },
  ];
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "turn/interrupt") state.running = null;
    return previous?.(method, params);
  };
  await workspace.interrupt();
  await settle();
  expect(
    harness.calls.filter((call) => call.method === "thread/queue/start").map((call) => call.params),
  ).toEqual([{ threadId: "shared", queuedSubmissionId: "q1" }]);
  expect(workspace.selectedConversation?.activeTurnId).toBe("queued-turn");
});

test("a failed stop continues nothing", async () => {
  const { workspace, harness, state } = await runningConversation();
  state.queue = [
    { id: "q1", clientUserMessageId: "c1", input: [{ type: "text", text: "Queued", text_elements: [] }] },
  ];
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "turn/interrupt"
      ? Promise.reject(new RpcError("refused", -32603))
      : previous?.(method, params);
  await workspace.interrupt();
  state.running = null;
  harness.emit("daemon/activeTurnsChanged", { ...activity(), activeTurns: [] });
  await settle();
  expect(harness.calls.map((call) => call.method)).not.toContain("thread/queue/start");
});
