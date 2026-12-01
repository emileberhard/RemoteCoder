import { afterEach, expect, test } from "bun:test";
import { RequestTimeout, RpcError } from "../src/gateway";
import { activity, cleanupWorkspaces, deferred, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

async function running() {
  const result = await setup();
  let active = true;
  result.harness.handler = (method) =>
    method === "daemon/activeTurns"
      ? { ...activity(), activeTurns: active ? [{ threadId: "shared", turnId: "active" }] : [] }
      : undefined;
  await result.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const conversation = () => {
    const value = result.workspace.selectedConversation;
    if (!value) throw new Error("The conversation is not open");
    return value;
  };
  expect(result.workspace.stopState(conversation())).toBe("ready");
  return { ...result, conversation, finish: () => (active = false) };
}

test("Stop disables as Stopping until the turn leaves active turns, and is not sent twice", async () => {
  const { workspace, harness, conversation, finish } = await running();
  const acknowledgement = deferred<unknown>();
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "turn/interrupt" ? acknowledgement.promise : previous?.(method, params);
  workspace.updateDraft({ text: "A draft keeps Stop reachable" });
  const stopping = workspace.interrupt();
  expect(workspace.stopState(conversation())).toBe("stopping");
  await workspace.interrupt();
  expect(harness.calls.filter((call) => call.method === "turn/interrupt")).toHaveLength(1);
  finish();
  acknowledgement.resolve({});
  await stopping;
  expect(conversation().activeTurnId).toBeNull();
  expect(workspace.stopState(conversation())).toBe("hidden");
});

test("an acknowledged Stop whose turn is still running reopens", async () => {
  const { workspace, conversation } = await running();
  await workspace.interrupt();
  expect(conversation().activeTurnId).toBe("active");
  expect(workspace.stopState(conversation())).toBe("ready");
});

test("a failed Stop shows a dismissible failure for its conversation and allows another attempt", async () => {
  const { workspace, harness, conversation } = await running();
  const previous = harness.handler;
  for (const [error, message] of [
    [new RpcError("Agent busy", -32603), "Couldn't stop the agent: Agent busy"],
    [
      new RequestTimeout("timeout"),
      "The gateway didn't confirm the Stop, so the agent may still be running.",
    ],
    [new Error("Gateway is disconnected"), "Couldn't reach the gateway, so the agent may still be running."],
  ] as const) {
    harness.handler = (method, params) =>
      method === "turn/interrupt" ? Promise.reject(error) : previous?.(method, params);
    await workspace.interrupt();
    expect(workspace.stopFailure).toBe(message);
    expect(workspace.stopState(conversation())).toBe("ready");
  }
  workspace.dismissStopFailure();
  expect(workspace.stopFailure).toBeUndefined();
});

test("turnNotRunning refreshes activity silently", async () => {
  const { workspace, harness, conversation, finish } = await running();
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method !== "turn/interrupt") return previous?.(method, params);
    finish();
    return Promise.reject(
      new RpcError("gone", -32600, { kind: "turnNotRunning", threadId: "shared", turnId: "active" }),
    );
  };
  await workspace.interrupt();
  expect(workspace.stopFailure).toBeUndefined();
  expect(conversation().activeTurnId).toBeNull();
  expect(workspace.stopState(conversation())).toBe("hidden");
});
