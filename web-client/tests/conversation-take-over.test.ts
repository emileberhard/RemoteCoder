import { afterEach, expect, test } from "bun:test";
import { RpcError } from "../src/gateway";
import { dispatchBlock } from "../src/workspace/conversation-activity";
import { activity, cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const external = (sessions: Record<string, unknown>[], codexAvailable = true) => ({
  ...activity(),
  externalActivity: { sessions, claudeAvailable: true, codexAvailable },
});

test("dispatch blocks follow native ConversationActivity rules", () => {
  expect(dispatchBlock(undefined, "shared", false)).toBe("unknown");
  expect(dispatchBlock(external([]), "shared", false)).toBeUndefined();
  expect(dispatchBlock(external([], false), "shared", false)).toBe("unknown");
  expect(
    dispatchBlock(external([{ threadId: "shared", state: "idle", owner: "client" }]), "shared", false),
  ).toBe("otherClient");
  expect(
    dispatchBlock(external([{ threadId: "shared", state: "working", owner: "gateway" }]), "shared", false),
  ).toBeUndefined();
  expect(dispatchBlock(external([{ threadId: "shared", state: "waiting" }]), "shared", false)).toBe(
    "externalWork",
  );
  expect(dispatchBlock(external([{ threadId: "shared", state: "unknown" }]), "shared", false)).toBe(
    "unknown",
  );
  expect(dispatchBlock(external([{ threadId: "shared", state: "working" }]), "shared", true)).toBeUndefined();
  expect(
    dispatchBlock(
      {
        ...external([{ threadId: "shared", state: "idle", owner: "client" }]),
        activeTurns: [{ threadId: "shared", turnId: "t" }],
      },
      "shared",
      false,
    ),
  ).toBeUndefined();
});

async function ownedElsewhere() {
  const result = await setup();
  const state = { owner: "client" as string | null, takeOver: undefined as Error | undefined };
  result.harness.handler = (method) => {
    if (method === "daemon/activeTurns")
      return external(state.owner ? [{ threadId: "shared", state: "idle", owner: state.owner }] : []);
    if (method === "conversation/takeOver") {
      if (state.takeOver) return Promise.reject(state.takeOver);
      state.owner = null;
      return {};
    }
    return undefined;
  };
  await result.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  return { ...result, state };
}

test("a conversation open in another client blocks dispatch until taken over", async () => {
  const { workspace, harness } = await ownedElsewhere();
  expect(workspace.dispatchBlock).toBe("otherClient");
  workspace.updateDraft({ model: "test-model", text: "Blocked" });
  await expect(workspace.send()).rejects.toThrow("open in another client");
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
  await workspace.takeOver();
  expect(harness.calls.find((call) => call.method === "conversation/takeOver")?.params).toEqual({
    threadId: "shared",
  });
  expect(workspace.dispatchBlock).toBeUndefined();
  expect(workspace.takeOverState).toBeUndefined();
  await workspace.send();
  expect(harness.calls.map((call) => call.method)).toContain("turn/start");
});

test("a failed take-over shows a dismissible failure and keeps the block", async () => {
  const { workspace, state } = await ownedElsewhere();
  state.takeOver = new RpcError("Codex Desktop refused", -32603);
  await workspace.takeOver();
  expect(workspace.takeOverState).toEqual({ pending: false, failure: "Codex Desktop refused" });
  expect(workspace.dispatchBlock).toBe("otherClient");
  workspace.dismissTakeOverFailure();
  expect(workspace.takeOverState).toBeUndefined();
});

test("external work and unknown coverage block Send Now", async () => {
  const { workspace, harness, state } = await ownedElsewhere();
  state.owner = null;
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "daemon/activeTurns"
      ? external([{ threadId: "shared", state: "working" }])
      : method === "thread/queue/list"
        ? { data: [{ id: "q1", clientUserMessageId: "c", input: [] }], nextCursor: null }
        : previous?.(method, params);
  await expect(workspace.startQueued("q1")).rejects.toThrow("active in another client");
  expect(workspace.dispatchBlock).toBe("externalWork");
  expect(harness.calls.map((call) => call.method)).not.toContain("thread/queue/start");
});
