import { afterEach, expect, test } from "bun:test";
import {
  allowsAction,
  distinctActiveExecution,
  inputReceipt,
  receiptOutcome,
  switchHeader,
  turnSwitch,
} from "../src/protocol/conversation-switching";
import {
  conversationHeader,
  forksAtTurnBoundaries,
  replaysFromGatewayHistory,
  subscribesToGatewayContent,
} from "../src/workspace/conversation-header";
import type { HostState } from "../src/workspace/host-services";
import {
  automationChat,
  followChatRequest,
  LinkedAutomationIndex,
} from "../src/workspace/linked-automations";
import { activity, cleanupWorkspaces, deferred, header, setup } from "./fixtures/workspace";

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
    effort: null,
  });
  const sameModel = { turnId: "turn-1", provider: "claude", model: "claude-test" } as const;
  expect(distinctActiveExecution(switchHeader({ ...wire, active: { ...sameModel, effort: "low" } }))).toEqual(
    {
      ...sameModel,
      effort: "low",
    },
  );
  expect(
    distinctActiveExecution(switchHeader({ ...wire, active: { ...sameModel, effort: null } })),
  ).toBeUndefined();
  expect(
    distinctActiveExecution(
      switchHeader({
        ...wire,
        selection: { ...wire.selection, effort: null },
        active: { ...sameModel, effort: "low" },
      }),
    ),
  ).toBeUndefined();
});

test("an unswitched header leaves listed actions to the provider and refuses unlisted ones", () => {
  const parsed = switchHeader({ ...wire, switched: undefined, active: null });
  expect(parsed.switched).toBe(false);
  expect(allowsAction(parsed, "steer")).toBeUndefined();
  expect(allowsAction(parsed, "fork")).toBe(false);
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
  expect(forksAtTurnBoundaries(thread, true)).toBe(false);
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
  ["claimed", "turn-2", "pending"],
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

test("an inactive chat's unresolved input is uncertain, never pending", () => {
  const receipt = inputReceipt({
    threadId: "codex-thread",
    inputId: "input-1",
    disposition: "unknown",
    reason: "inactiveUnknown",
  });
  expect(receiptOutcome(receipt).kind).toBe("uncertain");
});

const receiptWith = (disposition: string, reason?: string, message?: string) =>
  receiptOutcome(
    inputReceipt({ threadId: "codex-thread", inputId: "input-1", disposition, reason, message }),
  );

for (const [disposition, reason, expected] of [
  ["wait", "busy", { kind: "notSent", reason: "The chat was busy, so this message wasn't sent." }],
  [
    "conflict",
    "revisionChanged",
    { kind: "notSent", reason: "The chat's model changed, so this message wasn't sent." },
  ],
  [
    "blocked",
    "legacySelectionIncompatible: the conversation no longer runs the rule's original harness",
    { kind: "notSent", reason: "The gateway didn't send this message." },
  ],
  ["notStarted", '{"code":-32603}', { kind: "notSent", reason: "The gateway didn't send this message." }],
  ["missing", "noEvidence", { kind: "uncertain", reason: "The gateway has no record of this message yet." }],
  [
    "exploded",
    "anything",
    { kind: "uncertain", reason: "The gateway couldn't confirm whether this message was sent." },
  ],
] as const) {
  test(`an older gateway's ${disposition} reason never reaches the user`, () => {
    expect(receiptWith(disposition, reason)).toEqual(expected);
  });
}

test("the gateway's own explanation replaces the local one", () => {
  const message = "Another device changed this chat's model. Send again to use the new one.";
  expect(receiptWith("conflict", "revisionChanged", message)).toEqual({ kind: "notSent", reason: message });
  expect(receiptWith("missing", undefined, "Still checking.")).toEqual({
    kind: "uncertain",
    reason: "Still checking.",
  });
  expect(receiptWith("wait", "busy", " ")).toEqual({
    kind: "notSent",
    reason: "The chat was busy, so this message wasn't sent.",
  });
});

test("unavailable evidence holds the message uncertain and refuses later ones", () => {
  const held = "The gateway can't check whether your earlier message started.";
  expect(receiptWith("unknown", "evidenceUnavailable", held)).toEqual({ kind: "uncertain", reason: held });
  expect(receiptWith("unknown", "evidenceUnavailable")).toEqual({
    kind: "uncertain",
    reason: "The gateway can't confirm this message yet, so it's holding later messages.",
  });
  expect(receiptWith("wait", "evidenceUnavailable")).toEqual({
    kind: "notSent",
    reason: "An earlier message is still unconfirmed, so this one wasn't sent.",
  });
});

test("a header carries the gateway's hold explanation and tolerates a malformed one", () => {
  const inputHold = { inputId: "input-1", reason: "evidenceUnavailable", message: "Later messages wait." };
  expect(switchHeader({ ...wire, inputHold }).inputHold).toEqual({ message: "Later messages wait." });
  expect(switchHeader(wire).inputHold).toBeNull();
  const malformed = switchHeader({ ...wire, inputHold: { inputId: "input-1" } });
  expect(malformed.inputHold).toBeNull();
  expect(malformed.selection.provider).toBe("claude");
});

test("a group adoption sends the whole envelope keyed by its primary rule", () => {
  expect(
    followChatRequest(
      switchHeader({ ...wire, revision: 9 }),
      "builder",
      [
        { id: "nightly", revision: 3 },
        { id: "weekly", revision: 7 },
      ],
      "adopt-1",
    ),
  ).toEqual({
    id: "nightly",
    expectedRevision: 3,
    requestId: "adopt-1",
    data: {
      follow_chat: {
        thread_id: "codex-thread",
        gateway_host: "builder",
        revision: 9,
        rules: { nightly: 3, weekly: 7 },
      },
    },
  });
  expect(() => followChatRequest(switchHeader(wire), "builder", [], "adopt-2")).toThrow();
});

test("every linked automation that does not follow the chat can adopt it, and only overrides keep their own model", () => {
  const address = { hostId: "mini", threadId: "codex-thread" };
  const chat = (follows: boolean, overrides: boolean) => ({
    gatewayHost: "builder",
    threadId: "codex-thread",
    followsChat: follows,
    overridesChat: overrides,
  });
  const index = new LinkedAutomationIndex();
  index.record({ hostId: "mini" }, [
    { id: "follower", revision: 1, chat: chat(true, false), address },
    { id: "override", revision: 2, chat: chat(false, true), address },
    { id: "legacy", revision: 3, chat: chat(false, false), address },
    { id: "elsewhere", revision: 4, chat: chat(false, true), address: { hostId: "mini", threadId: "other" } },
  ]);
  const linked = index.linked(address);
  expect(linked?.adoptable.map((rule) => rule.id)).toEqual(["override", "legacy"]);
  expect(linked?.summary).toBe("1 automation follows this chat · 1 keeps its own model · 1 attached");
  index.followed(["override", "legacy"]);
  expect(index.linked(address)?.summary).toBe("3 automations follow this chat");
});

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

const switchedAddress = { hostId: "mini", threadId: "claude_switched" };
const agentItem = (id: string, text: string) => ({ type: "agentMessage", id, text, phase: null });

async function openObservedSwitchedChat(
  handler: (method: string, params: Record<string, unknown>) => unknown,
) {
  const { workspace, harness } = await setup();
  harness.handler = (method, params) => {
    const custom = handler(method, params);
    if (custom !== undefined) return custom;
    if (method === "thread/list")
      return { data: [{ ...header("claude_switched"), rcConversation: switchedChat }], nextCursor: null };
    if (method === "conversation/resolve") return switchedChat;
    if (method === "conversation/subscriptions/set")
      return {
        subscriptions: (params.threadIds as string[]).map((threadId) => ({
          threadId,
          epoch: "e1",
          watermark: 12,
          resyncRequired: false,
        })),
      };
  };
  harness.emit("daemon/ready", {
    notificationEpoch: "e1",
    notificationSequence: 10,
    capabilities: { conversationSwitching: true },
  });
  await workspace.refreshHost("mini");
  await workspace.selectConversation(switchedAddress);
  harness.emitFrame({
    method: "turn/started",
    params: { threadId: "claude_switched", turn: { id: "turn-1", status: "inProgress" } },
    rcSequence: 11,
  });
  harness.emitFrame({
    method: "item/started",
    params: { threadId: "claude_switched", turnId: "turn-1", item: agentItem("m1", "") },
    rcSequence: 12,
  });
  harness.emit("item/agentMessage/delta", { threadId: "claude_switched", itemId: "m1", delta: "Hello" });
  await new Promise((resolve) => setTimeout(resolve, 0));
  return { workspace, harness };
}

function reconnect(
  workspace: Awaited<ReturnType<typeof setup>>["workspace"],
  harness: Awaited<ReturnType<typeof setup>>["harness"],
) {
  const host = workspace.getSnapshot().hosts.find((state) => state.host.id === "mini") as HostState;
  workspace["sessions"].disconnected(host);
  harness.connection = 2;
  harness.emit("daemon/ready", {
    notificationEpoch: "e1",
    notificationSequence: 20,
    capabilities: { conversationSwitching: true },
  });
  return workspace.restoreContext({ hostId: "mini" });
}

const historyReads = (harness: Awaited<ReturnType<typeof setup>>["harness"]) =>
  harness.calls.filter((call) => call.method === "thread/items/list").length;

test("a reconnect replays only the switched chat's missed tail, in order and without duplicates", async () => {
  const cursors: unknown[] = [];
  const replays: Record<string, unknown>[] = [];
  let reconnected = false;
  const { workspace, harness } = await openObservedSwitchedChat((method, params) => {
    if (method === "conversation/subscriptions/set" && reconnected) {
      cursors.push(params.cursors);
      harness.emitFrame({
        method: "turn/completed",
        params: { threadId: "claude_switched", turn: { id: "turn-1", status: "completed", error: null } },
        rcSequence: 14,
      });
      harness.emitFrame({
        method: "item/completed",
        params: { threadId: "claude_switched", turnId: "turn-1", item: agentItem("m2", "Second") },
        rcSequence: 16,
      });
      return {
        subscriptions: [{ threadId: "claude_switched", epoch: "e1", watermark: 15, resyncRequired: false }],
      };
    }
    if (method === "daemon/replayNotifications") {
      replays.push(params);
      return {
        epoch: "e1",
        throughSequence: 16,
        hasMore: false,
        evictedBefore: false,
        gapBefore: false,
        skipped: [],
        notifications: [
          {
            sequence: 13,
            message: {
              method: "item/completed",
              params: { threadId: "claude_switched", turnId: "turn-1", item: agentItem("m1", "Hello world") },
            },
          },
          {
            sequence: 14,
            message: {
              method: "turn/completed",
              params: {
                threadId: "claude_switched",
                turn: { id: "turn-1", status: "completed", error: null },
              },
            },
          },
          {
            sequence: 16,
            message: {
              method: "item/completed",
              params: { threadId: "claude_switched", turnId: "turn-1", item: agentItem("m2", "Second") },
            },
          },
        ],
      };
    }
  });
  expect(workspace.selectedConversation?.rows.map((row) => row.entry.item)).toMatchObject([
    { id: "m1", text: "Hello" },
  ]);
  const reads = historyReads(harness);
  reconnected = true;
  await reconnect(workspace, harness);
  expect(cursors).toEqual([[{ threadId: "claude_switched", epoch: "e1", afterSequence: 12 }]]);
  expect(replays).toEqual([{ threadId: "claude_switched", epoch: "e1", afterSequence: 12, limit: 1000 }]);
  expect(historyReads(harness)).toBe(reads);
  const conversation = workspace.selectedConversation;
  expect(
    conversation?.rows.map((row) => [row.entry.item.id, (row.entry.item as { text: string }).text]),
  ).toEqual([
    ["m1", "Hello world"],
    ["m2", "Second"],
  ]);
  expect(conversation?.activeTurnId).toBeNull();
  expect(conversation?.turns.get("turn-1")?.status).toBe("completed");
  harness.emit("item/agentMessage/delta", { threadId: "claude_switched", itemId: "m1", delta: " again" });
  expect(workspace.selectedConversation?.rows[0]?.entry.item).toMatchObject({ text: "Hello world" });
});

for (const [name, resync, page] of [
  ["the gateway requires a resync", true, undefined],
  [
    "the replay reports a gap",
    false,
    { epoch: "e1", throughSequence: 15, hasMore: false, gapBefore: true, skipped: [], notifications: [] },
  ],
  [
    "the replay skipped an oversized notification",
    false,
    {
      epoch: "e1",
      throughSequence: 15,
      hasMore: false,
      gapBefore: false,
      skipped: [{ sequence: 13, threadId: "claude_switched" }],
      notifications: [],
    },
  ],
  [
    "a message is still streaming after the replay",
    false,
    { epoch: "e1", throughSequence: 15, hasMore: false, gapBefore: false, skipped: [], notifications: [] },
  ],
] as const)
  test(`a reconnect reloads the whole chat when ${name}`, async () => {
    let reconnected = false;
    const { workspace, harness } = await openObservedSwitchedChat((method) => {
      if (method === "conversation/subscriptions/set" && reconnected)
        return {
          subscriptions: [
            { threadId: "claude_switched", epoch: "e1", watermark: 15, resyncRequired: resync },
          ],
        };
      if (method === "daemon/replayNotifications") return page;
      if (method === "thread/items/list" && reconnected)
        return {
          data: [{ turnId: "turn-1", isComplete: true, item: agentItem("m1", "Hello world") }],
          nextCursor: null,
        };
    });
    const reads = historyReads(harness);
    reconnected = true;
    await reconnect(workspace, harness);
    expect(harness.calls.some((call) => call.method === "daemon/replayNotifications")).toBe(!resync);
    expect(historyReads(harness)).toBeGreaterThan(reads);
    expect(workspace.selectedConversation?.rows[0]?.entry.item).toMatchObject({ text: "Hello world" });
  });

test("a slow header read from a turn start cannot resurrect the execution a later read settled", async () => {
  const running = deferred<unknown>();
  let reads = 0;
  const { workspace, harness } = await openObservedSwitchedChat((method) => {
    if (method === "conversation/resolve" && ++reads > 1)
      return reads === 2 ? running.promise : { ...switchedChat, active: null };
  });
  harness.emit("turn/completed", {
    threadId: "claude_switched",
    turn: { id: "turn-1", status: "completed", error: null },
  });
  await Promise.resolve();
  running.resolve({ ...switchedChat, active: { turnId: "turn-1", provider: "codex", model: "test-model" } });
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(reads).toBe(3);
  expect(workspace.selectedConversation?.header.switching?.active).toBeNull();
});

test("a header at the same revision replaces a stale running execution", async () => {
  const { workspace, harness } = await openObservedSwitchedChat(() => undefined);
  harness.emit("conversation/changed", {
    ...switchedChat,
    active: { turnId: "turn-1", provider: "codex", model: "test-model" },
  });
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(workspace.selectedConversation?.header.switching?.active?.turnId).toBe("turn-1");
  harness.emit("conversation/changed", { ...switchedChat, active: null });
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(workspace.selectedConversation?.header.switching?.active).toBeNull();
});

test("a switched chat without fork, compaction or voice refuses them with one explanation", async () => {
  const { workspace } = await openSwitchedChat();
  expect(workspace.supports(switchedAddress, "fork")).toBe(false);
  expect(workspace.supports(switchedAddress, "compaction")).toBe(false);
  expect(workspace.supports(switchedAddress, "queue")).toBe(true);
  expect(workspace.supportsItemForks(switchedAddress)).toBe(false);
  await expect(workspace.fork(switchedAddress)).rejects.toThrow("Not available in this chat.");
  await expect(workspace.prepareVoiceConversation()).rejects.toThrow("Not available in this chat.");
  workspace.updateDraft({ text: "/compact" });
  await expect(workspace.send()).rejects.toThrow("Not available in this chat.");
});

test("editing in a switched chat forks with the model that answered, or the one picked before sending", async () => {
  const forkSelection = { ...codexSelection, provider: "claude", model: "sonnet", effort: "high" };
  const forked = {
    ...switchedChat,
    threadId: "forked",
    revision: 1,
    selection: forkSelection,
    actions: [...switchedChat.actions, "fork"],
  };
  for (const [picked, expectedSave] of [
    [false, undefined],
    [true, { provider: "codex", model: "test-model" }],
  ] as const) {
    const saves: Record<string, unknown>[] = [];
    const { workspace, harness } = await openSwitchedChat();
    const previous = harness.handler;
    harness.handler = (method, params) => {
      if (method === "conversation/resolve" && params.turnId === "t2")
        return { ...switchedChat, turnSelection: forkSelection };
      if (method === "thread/fork") return { thread: { ...header("forked"), rcConversation: forked } };
      if (method === "conversation/settings/update") {
        saves.push(params);
        return {
          status: "saved",
          conversation: { ...forked, revision: 2, selection: params.selection },
        };
      }
      return previous?.(method, params);
    };
    await workspace.editAsFork(switchedAddress, { turnId: "t2", lastTurnId: "t1", text: "Try again" });
    expect(workspace.draft).toMatchObject({
      text: "Try again",
      provider: "claude",
      model: "sonnet",
      effort: "high",
      forkPoint: { threadId: "claude_switched", lastTurnId: "t1" },
    });
    if (picked)
      await workspace.chooseModel(
        workspace.choices().find((choice) => choice.provider === "codex" && choice.id === "test-model"),
      );
    await workspace.send();
    expect(harness.calls.find((call) => call.method === "thread/fork")?.params).toMatchObject({
      threadId: "claude_switched",
      lastTurnId: "t1",
    });
    if (expectedSave)
      expect(saves).toMatchObject([{ threadId: "forked", expectedRevision: 1, selection: expectedSave }]);
    else expect(saves).toEqual([]);
    expect(harness.calls.find((call) => call.method === "conversation/input/submit")?.params).toMatchObject({
      threadId: "forked",
      expectedRevision: picked ? 2 : 1,
    });
  }
});

test("a selection save that loses its connection is resent with the same request until it resolves", async () => {
  const saves: Record<string, unknown>[] = [];
  const { workspace, harness } = await openSwitchedChat();
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "conversation/settings/update") {
      saves.push(params);
      if (saves.length === 1) throw new Error("Connection lost");
    }
    return previous?.(method, params);
  };
  await workspace.chooseModel(
    workspace.choices().find((choice) => choice.provider === "claude" && choice.id === "sonnet"),
  );
  expect(saves).toHaveLength(2);
  expect(saves[1]?.requestId).toBe(saves[0]?.requestId);
  expect(workspace.selectedConversation?.header.switching?.revision).toBe(5);
  expect(workspace.settingsFeedback).toBeUndefined();
});

for (const disposition of ["conflict", "skipped", "notStarted", "wait", "unknown", "wrongInput"]) {
  test("switched steer settles by exact receipt without a resend: " + disposition, async () => {
    const { workspace, harness } = await openSwitchedChat();
    workspace.updateDraft({ text: "Begin" });
    await workspace.send();
    harness.calls = [];
    const original = {
      id: "image",
      name: "photo.jpg",
      path: "/uploads/photo.jpg",
      bytes: 16,
      type: "image/jpeg",
      sha256: "hash",
    };
    const newer = { ...original, id: "new", name: "new.jpg", path: "/uploads/new.jpg" };
    const previous = harness.handler;
    harness.handler = (method, params) => {
      if (method === "conversation/input/submit") {
        workspace.updateDraft({
          text: disposition === "skipped" ? "Original plus" : "Newer",
          attachments: [newer],
        });
        return {
          threadId: params.threadId,
          inputId: disposition === "wrongInput" ? "other" : params.inputId,
          disposition: disposition === "wrongInput" ? "skipped" : disposition,
          reason:
            disposition === "wait"
              ? "busy"
              : disposition === "unknown"
                ? "inactiveUnknown"
                : disposition === "conflict"
                  ? "turnChanged"
                  : "turnNotRunning",
        };
      }
      return previous?.(method, params);
    };
    workspace.updateDraft({ text: "Original", attachments: [original] });
    await expect(workspace.send()).rejects.toThrow();
    const submits = harness.calls.filter((call) =>
      ["conversation/input/submit", "turn/start", "turn/steer"].includes(call.method),
    );
    expect(submits).toHaveLength(1);
    expect(submits[0]?.params).toMatchObject({ ifActive: "steer", expectedTurnId: "turn-9" });
    if (disposition === "unknown" || disposition === "wrongInput") {
      expect(workspace.draft.uncertain).toBe(String(submits[0]?.params.inputId));
      expect(workspace.draft.attachments).toEqual([newer]);
      expect(workspace.draft.text).toBe("Newer");
    } else {
      expect(workspace.draft.uncertain).toBeUndefined();
      expect(workspace.draft.text).toBe(disposition === "skipped" ? "Original plus" : "Original\nNewer");
      expect(workspace.draft.attachments).toEqual([original, newer]);
      expect(workspace.selectedConversation?.rows.some((row) => row.steer)).toBe(false);
    }
  });
}

test("a send whose acknowledgement is lost reads the same input back instead of resending", async () => {
  const { workspace, harness } = await openSwitchedChat();
  const previous = harness.handler;
  harness.handler = (method, params) => {
    if (method === "conversation/input/submit") throw new Error("Connection lost");
    if (method === "conversation/input/read")
      return {
        threadId: params.threadId,
        inputId: params.inputId,
        disposition: "accepted",
        turnId: "turn-7",
      };
    return previous?.(method, params);
  };
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  const submits = harness.calls.filter((call) => call.method === "conversation/input/submit");
  const read = harness.calls.find((call) => call.method === "conversation/input/read")?.params;
  expect(submits).toHaveLength(1);
  expect(read).toEqual({ threadId: "claude_switched", inputId: submits[0]?.params.inputId });
  expect(workspace.selectedConversation?.activeTurnId).toBe("turn-7");
});

test("a send without delivery evidence stays unconfirmed, is never resent and shows the chat's hold", async () => {
  const { workspace, harness } = await openSwitchedChat();
  const previous = harness.handler;
  const held = "The gateway can't check whether this message started. Later messages wait.";
  harness.handler = (method, params) => {
    if (method === "conversation/input/submit")
      return {
        threadId: params.threadId,
        inputId: params.inputId,
        disposition: "unknown",
        reason: "evidenceUnavailable",
        message: held,
      };
    return previous?.(method, params);
  };
  workspace.updateDraft({ text: "Hello" });
  await expect(workspace.send()).rejects.toThrow(held);
  expect(harness.calls.filter((call) => call.method === "conversation/input/submit")).toHaveLength(1);
  expect(harness.calls.some((call) => call.method === "conversation/input/read")).toBe(false);
  expect(workspace.selectedConversation?.rows.at(-1)).toMatchObject({ delivery: "uncertain", error: held });
  harness.emit("conversation/changed", {
    ...switchedChat,
    revision: 5,
    inputHold: { inputId: "x", message: held },
  });
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(workspace.selectedConversation?.header.switching?.inputHold).toEqual({ message: held });
});

test("activity on a switched chat waits for every harness that may still own its turn", async () => {
  const { workspace, harness } = await openObservedSwitchedChat(() => undefined);
  harness.emit("conversation/changed", {
    ...switchedChat,
    revision: 6,
    active: { turnId: "turn-1", provider: "claude", model: "sonnet" },
  });
  await new Promise((resolve) => setTimeout(resolve, 0));
  harness.emit("daemon/activeTurnsChanged", { ...activity(), coverage: { codex: true, claude: false } });
  expect(workspace.selectedConversation?.activeTurnId).toBeUndefined();
  harness.emit("daemon/activeTurnsChanged", activity());
  expect(workspace.selectedConversation?.activeTurnId).toBeNull();
});
