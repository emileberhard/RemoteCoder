import { afterEach, expect, test } from "bun:test";
import {
  allowsAction,
  distinctActiveExecution,
  inputReceipt,
  receiptOutcome,
  switchHeader,
  turnSwitch,
} from "../src/protocol/conversation-switching";
import { automationChat } from "../src/ui/automations/automations-panel";
import {
  conversationHeader,
  forksAtTurnBoundaries,
  replaysFromGatewayHistory,
  subscribesToGatewayContent,
} from "../src/workspace/conversation-header";
import { cleanupWorkspaces, header, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const wire = {
  threadId: "codex-thread",
  cwd: "/workspace",
  revision: 4,
  selection: {
    provider: "claude",
    model: "claude-test",
    effort: "high",
    route: null,
    serviceTier: null,
    summary: null,
  },
  observationMode: "gateway",
  switched: true,
  actions: ["switch", "start", "steer", "queue", "teleport"],
  active: { turnId: "turn-1", provider: "codex", model: "rcjob-mock" },
};

test("a switched header drops unknown actions and exposes the still-running execution", () => {
  const parsed = switchHeader(wire);
  expect([...parsed.actions]).toEqual(["switch", "start", "steer", "queue"]);
  expect(allowsAction(parsed, "queue")).toBe(true);
  expect(allowsAction(parsed, "fork")).toBe(false);
  expect(distinctActiveExecution(parsed)).toEqual({
    turnId: "turn-1",
    provider: "codex",
    model: "rcjob-mock",
  });
});

test("an unswitched header leaves action decisions to the provider", () => {
  const parsed = switchHeader({ ...wire, switched: undefined, active: null });
  expect(parsed.switched).toBe(false);
  expect(allowsAction(parsed, "fork")).toBeUndefined();
  expect(distinctActiveExecution(parsed)).toBeUndefined();
});

test("an unknown harness or observation mode is rejected", () => {
  expect(() => switchHeader({ ...wire, selection: { ...wire.selection, provider: "mystery" } })).toThrow();
  expect(() => switchHeader({ ...wire, observationMode: "mirror" })).toThrow();
});

test("the thread's rcConversation owns provider, model, effort and observation", () => {
  const thread = conversationHeader({ ...header("codex-thread"), rcConversation: wire }, "codex");
  expect(thread.provider).toBe("claude");
  expect(thread.model).toBe("claude-test");
  expect(thread.reasoningEffort).toBe("high");
  expect(replaysFromGatewayHistory(thread)).toBe(true);
  expect(subscribesToGatewayContent(thread)).toBe(true);
  expect(forksAtTurnBoundaries(thread)).toBe(false);
});

test("a thread without rcConversation keeps the provider it was read with", () => {
  const thread = conversationHeader(header("claude_thread"), "claude");
  expect(thread.switching).toBeUndefined();
  expect(thread.provider).toBe("claude");
  expect(subscribesToGatewayContent(thread)).toBe(true);
});

test("a malformed turn marker is ignored rather than failing the transcript", () => {
  expect(turnSwitch({ provider: "claude", model: "claude-test", revision: 2, coverage: "partial" })).toEqual({
    provider: "claude",
    model: "claude-test",
    revision: 2,
    coverage: "partial",
  });
  expect(
    turnSwitch({ provider: "claude", model: "claude-test", revision: 2, coverage: "most" }),
  ).toBeUndefined();
});

for (const [disposition, turnId, expected] of [
  ["accepted", "turn-2", "started"],
  ["recovering", "turn-2", "started"],
  ["accepted", null, "uncertain"],
  ["delivered", "turn-2", "steered"],
  ["claimed", null, "pending"],
  ["sending", null, "pending"],
  ["unknown", null, "pending"],
  ["wait", null, "notSent"],
  ["conflict", null, "notSent"],
  ["notStarted", null, "notSent"],
  ["missing", null, "uncertain"],
  ["exploded", null, "uncertain"],
] as const) {
  test(`a ${disposition} receipt${turnId ? " with a turn" : ""} reads as ${expected}`, () => {
    const receipt = inputReceipt({ threadId: "codex-thread", inputId: "input-1", disposition, turnId });
    expect(receiptOutcome(receipt).kind).toBe(expected);
  });
}

test("an automation's chat link reads follow and override flags", () => {
  expect(
    automationChat({
      gateway_host: "builder",
      thread_id: "codex-thread",
      follow_chat: false,
      override: true,
    }),
  ).toEqual({ gatewayHost: "builder", threadId: "codex-thread", followsChat: false, overridesChat: true });
  expect(automationChat(undefined)).toBeUndefined();
});

const codexSelection = {
  provider: "codex",
  model: "test-model",
  effort: "high",
  route: null,
  serviceTier: null,
  summary: null,
};
const switchedChat = {
  ...wire,
  threadId: "claude_switched",
  selection: codexSelection,
  actions: ["switch", "start", "steer", "queue"],
  active: null,
};

async function openSwitchedChat(saves: Record<string, unknown>[] = []) {
  const { workspace, harness } = await setup();
  harness.handler = (method, params) => {
    if (method === "thread/list")
      return { data: [{ ...header("claude_switched"), rcConversation: switchedChat }], nextCursor: null };
    if (method === "conversation/resolve") return switchedChat;
    if (method === "conversation/settings/update") {
      saves.push(params);
      return {
        status: "saved",
        conversation: { ...switchedChat, revision: 5, selection: params.selection },
      };
    }
    if (method === "conversation/input/submit")
      return {
        threadId: params.threadId,
        inputId: params.inputId,
        disposition: "accepted",
        turnId: "turn-9",
      };
  };
  harness.emit("daemon/ready", { capabilities: { conversationSwitching: true } });
  await workspace.refreshHost("mini");
  await workspace.selectConversation({ hostId: "mini", threadId: "claude_switched" });
  return { workspace, harness };
}

test("a switched chat sends through input/submit under its header's provider, not its id prefix", async () => {
  const { workspace, harness } = await openSwitchedChat();
  expect(workspace.selectedConversation?.header.provider).toBe("codex");
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  const submit = harness.calls.find((call) => call.method === "conversation/input/submit")?.params;
  expect(submit).toMatchObject({ threadId: "claude_switched", ifActive: "queue", expectedRevision: 4 });
  expect(typeof submit?.inputId).toBe("string");
  expect(harness.calls.some((call) => ["turn/start", "thread/resume"].includes(call.method))).toBe(false);
  expect(workspace.selectedConversation?.activeTurnId).toBe("turn-9");
  expect(workspace.draft.text).toBe("");
});

test("picking another harness on a switched chat saves the revisioned selection without sending", async () => {
  const saves: Record<string, unknown>[] = [];
  const { workspace, harness } = await openSwitchedChat(saves);
  await workspace.chooseModel(
    workspace.choices().find((choice) => choice.provider === "claude" && choice.id === "sonnet"),
  );
  expect(saves).toHaveLength(1);
  expect(saves[0]).toMatchObject({
    threadId: "claude_switched",
    expectedRevision: 4,
    selection: { provider: "claude", model: "sonnet", route: null, serviceTier: null, summary: null },
  });
  expect(typeof saves[0]?.requestId).toBe("string");
  expect(harness.calls.some((call) => call.method === "conversation/input/submit")).toBe(false);
  expect(workspace.selectedConversation?.header.switching?.revision).toBe(5);
  expect(workspace.selectedConversation?.header).toMatchObject({ provider: "claude", model: "sonnet" });
});
