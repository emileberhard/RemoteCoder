import { afterEach, expect, jest, test } from "bun:test";
import { turnOutcomes } from "../src/ui/chat/transcript/turn-outcomes";
import { antigravityStatus, supportsFeature } from "../src/workspace/antigravity-status";
import { Workspace } from "../src/workspace/workspace";
import {
  cleanupWorkspaces,
  Harness,
  header,
  host,
  MemoryStorage,
  model,
  setup,
  workspaces,
} from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const gemini = {
  ...model,
  id: "antigravity/gemini-4-neon",
  model: "antigravity/gemini-4-neon",
  displayName: "Gemini 4 Neon",
  agentProvider: "antigravity",
  serviceTiers: [{ id: "fast" }, { id: "ultrafast" }],
};
const status = {
  enabled: true,
  steersRunningTurns: true,
  status: "ok",
  plan: "Google AI Pro",
  modelAvailable: true,
  error: null,
  credits: { remainingCredits: 17.5, observedAt: 1_796_052_600 },
  quota: {
    windows: [
      {
        id: "gemini-weekly",
        label: "Weekly",
        durationMinutes: 10080,
        usedPercent: 25,
        resetsAt: 4_000_000_000,
        model: null,
        observedAt: 1_796_052_600,
      },
    ],
    error: null,
    revision: 1,
  },
};

test("Gemini actions use the host feature list and ignore unknown entries", () => {
  const available = antigravityStatus({ enabled: true, features: ["fork", "future", "queue"] });
  expect([...available.features]).toEqual(["fork", "queue"]);
  expect(supportsFeature(antigravityStatus({ enabled: true }), "antigravity", "fork")).toBe(false);
  expect(supportsFeature(undefined, "antigravity", "queue")).toBe(false);
  expect(supportsFeature(undefined, "claude", "queue")).toBe(true);
});

test("an opted-in gateway lists Gemini history, offers Gemini and starts it without Codex-only fields", async () => {
  let gateway: Harness | undefined;
  const workspace = new Workspace((_host, event) => (gateway = new Harness(event)), new MemoryStorage());
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  if (!gateway) throw new Error("Missing gateway");
  const harness = gateway;
  const argon = {
    ...gemini,
    id: "antigravity/gemini-4-argon",
    model: "antigravity/gemini-4-argon",
    displayName: "Gemini 4 Argon",
    supportedReasoningEfforts: [],
    defaultReasoningEffort: null,
    isDefault: true,
  };
  harness.handler = (method) => {
    if (method === "model/list") return { data: [model, gemini, argon], nextCursor: null };
    if (method === "antigravity/thread/list") return { data: [header("antigravity_old")], nextCursor: null };
    if (method === "thread/start") return { thread: header(`antigravity_${crypto.randomUUID()}`) };
  };
  harness.emit("daemon/ready", { capabilities: { antigravity: true }, antigravity: status });
  await workspace.refreshHost("mini");
  expect(harness.calls.some((call) => call.method === "antigravity/thread/list")).toBe(true);
  const choice = workspace.choices().find((choice) => choice.provider === "antigravity");
  expect(choice).toMatchObject({ name: "Gemini 4 Neon", fast: false, ultrafast: false });
  expect(workspace.getSnapshot().geminiUsage?.account).toMatchObject({
    title: "mini",
    plan: "Google AI Pro",
  });
  expect(workspace.getSnapshot().geminiUsage?.account).not.toHaveProperty("credits");
  workspace.setModelVisible("antigravity", gemini.id, false);
  const remaining = workspace.choices().filter((candidate) => candidate.provider === "antigravity");
  expect(remaining).toMatchObject([{ id: argon.id, efforts: [], defaultEffort: "" }]);
  await workspace.chooseModel(remaining[0]);
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  const start = harness.calls.find((call) => call.method === "thread/start")?.params;
  expect(start).toMatchObject({ provider: "antigravity", model: argon.id });
  expect(start).not.toHaveProperty("route");
  expect(start).not.toHaveProperty("acceptProviderFallback");
  expect(start).not.toHaveProperty("serviceTier");
});

test("Gemini failed turns keep their failure in paged history and live events", async () => {
  const { workspace, harness } = await setup();
  const address = { hostId: "mini", threadId: "antigravity_history" };
  const failed = {
    id: "history-turn",
    status: "failed",
    error: { message: "Quota exhausted" },
    rcInferenceRoute: { id: "vertex", name: "Stretch Vertex" },
  };
  harness.handler = (method) => {
    if (method === "thread/read") return { thread: { ...header(address.threadId), turns: [failed] } };
    if (method === "thread/turns/list") return { data: [failed], nextCursor: null };
    if (method === "thread/items/list")
      return {
        data: [
          {
            turnId: failed.id,
            startedAtOrdinal: 1,
            isComplete: true,
            item: { type: "agentMessage", id: "partial", text: "Partial response" },
          },
        ],
        nextCursor: null,
      };
  };
  harness.emit("daemon/ready", {
    capabilities: { antigravity: true, conversationRoutes: true },
    antigravity: status,
  });
  await workspace.selectConversation(address);
  const reopened = workspace.selectedConversation;
  expect(reopened && turnOutcomes(reopened).get(failed.id)).toEqual({
    kind: "failed",
    text: "Quota exhausted",
  });

  const live = {
    id: "live-turn",
    status: "inProgress",
    rcInferenceRoute: { id: "subscription", name: "Google AI Pro" },
  };
  harness.emit("turn/started", { threadId: address.threadId, turn: live });
  harness.emit("turn/completed", {
    threadId: address.threadId,
    turn: { ...failed, id: live.id, rcInferenceRoute: live.rcInferenceRoute },
  });
  expect(workspace.selectedConversation?.turns.get(live.id)).toEqual({
    status: "failed",
    error: "Quota exhausted",
    observedLive: true,
  });
});

test("a Gemini window reads full with no reset once its reset passes, at the reset itself", () => {
  jest.useFakeTimers();
  try {
    let gateway: Harness | undefined;
    const workspace = new Workspace((_host, event) => (gateway = new Harness(event)), new MemoryStorage());
    workspaces.push(workspace);
    workspace.configureHosts([host("mini")]);
    if (!gateway) throw new Error("Missing gateway");
    const reset = Date.now() / 1000 + 60;
    const fiveHour = {
      ...status.quota.windows[0],
      id: "gemini-5h",
      label: "5-hour",
      durationMinutes: 300,
      usedPercent: 51,
      resetsAt: reset,
    };
    gateway.emit("daemon/ready", {
      capabilities: { antigravity: true },
      antigravity: { ...status, quota: { ...status.quota, windows: [...status.quota.windows, fiveHour] } },
    });
    expect(workspace.getSnapshot().geminiUsage?.fiveHour).toMatchObject({
      remainingPercent: 49,
      resetsAt: reset,
    });
    jest.advanceTimersByTime(60_000);
    expect(workspace.getSnapshot().geminiUsage?.fiveHour).toMatchObject({
      remainingPercent: 100,
      resetsAt: undefined,
    });
    expect(workspace.getSnapshot().geminiUsage?.weekly).toMatchObject({ remainingPercent: 75 });
  } finally {
    jest.useRealTimers();
  }
});

test("Ultrafast is chosen explicitly and reaches the new thread until Standard clears it", async () => {
  let harness: Harness | undefined;
  const workspace = new Workspace((_host, event) => (harness = new Harness(event)), new MemoryStorage());
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  if (!harness) throw new Error("Missing gateway");
  const gateway = harness;
  const capable = { ...model, serviceTiers: [{ id: "fast" }, { id: "ultrafast" }] };
  gateway.handler = (method) => (method === "model/list" ? { data: [capable], nextCursor: null } : undefined);
  await workspace.refreshHost("mini");
  await workspace.chooseModel(workspace.choices().find((choice) => choice.id === capable.id));
  await workspace.chooseSpeed("ultrafast");
  expect(workspace.draft).toMatchObject({ fast: true, serviceTier: "ultrafast" });
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  expect(gateway.calls.find((call) => call.method === "thread/start")?.params.serviceTier).toBe("ultrafast");
  await workspace.chooseSpeed("standard");
  expect(workspace.draft).toMatchObject({ fast: false });
  expect(workspace.draft.serviceTier ?? null).toBeNull();
});

test("Gemini jobs stay with their parent and open with the subagent return route", async () => {
  const { workspace, harness } = await setup();
  const parent = { hostId: "mini", threadId: "claude_parent" };
  const child = { hostId: "mini", threadId: "antigravity_job" };
  const root = "antigravity_root";
  const relation = { parentThreadId: parent.threadId, parentAccountId: null, agentId: "job:gemini" };
  harness.handler = (method, params) => {
    if (method === "claude/thread/list") return { data: [header(parent.threadId)], nextCursor: null };
    if (method === "antigravity/thread/list")
      return { data: [header(child.threadId), header(root)], nextCursor: null };
    if (method === "thread/read") return { thread: header(String(params.threadId)) };
    if (method === "conversation/agents/classify") {
      const ids = params.threadIds as string[];
      return {
        relations: ids.includes(child.threadId) ? { [child.threadId]: relation } : {},
        knownRoots: ids.filter((id) => id !== child.threadId),
        warnings: [],
      };
    }
  };
  harness.emit("daemon/ready", { capabilities: { antigravity: true }, antigravity: status });
  await workspace.refreshHost("mini");
  workspace.setSettledFolded(false);
  workspace.openDrawer();
  const rows = workspace.conversationDrawer.sections.flatMap((section) =>
    section.rows.map((row) => row.address.threadId),
  );
  expect(rows).toContain(parent.threadId);
  expect(rows).toContain(root);
  expect(rows).not.toContain(child.threadId);
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === child.threadId)).toMatchObject({
    agentClassification: { kind: "child", relation },
  });

  await workspace.selectConversation(parent);
  await workspace.openAgentConversation(child, parent);
  expect(workspace.selectedConversation).toMatchObject({
    status: "ready",
    header: { provider: "antigravity", agentClassification: { kind: "child", relation } },
  });
  expect(workspace.getSnapshot().agentNavigation).toEqual({ parent, child });
  await workspace.returnToAgentParent();
  expect(workspace.getSnapshot().selected).toEqual(parent);
  expect(workspace.getSnapshot().agentNavigation).toBeUndefined();
});

test("a legacy gateway refusal leaves Gemini visible while Codex and Claude are classified", async () => {
  let gateway: Harness | undefined;
  const workspace = new Workspace((_host, event) => (gateway = new Harness(event)), new MemoryStorage());
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  if (!gateway) throw new Error("Missing gateway");
  const harness = gateway;
  harness.handler = (method, params) => {
    if (method === "claude/thread/list") return { data: [header("claude_recent")], nextCursor: null };
    if (method === "antigravity/thread/list")
      return { data: [header("antigravity_recent")], nextCursor: null };
    if (method === "conversation/agents/classify") {
      const ids = params.threadIds as string[];
      if (ids.some((id) => id.startsWith("antigravity_")))
        throw new Error("conversation/agents/classify is not available in Antigravity conversations");
      return { relations: {}, knownRoots: ids, warnings: [] };
    }
  };
  const reading = workspace.refreshHost("mini");
  harness.emit("daemon/ready", { capabilities: { antigravity: true }, antigravity: status });
  await reading;
  await new Promise((resolve) => setTimeout(resolve, 0));
  workspace.setSettledFolded(false);
  workspace.openDrawer();
  await new Promise((resolve) => setTimeout(resolve, 0));
  const rows = workspace.conversationDrawer.sections.flatMap((section) =>
    section.rows.map((row) => row.address.threadId),
  );
  expect(rows).toContain("antigravity_recent");
  expect(rows).toContain("shared");
  expect(workspace.selectedHost?.history).toBe("ready");
  expect(workspace.conversationDrawer.hostStates.flatMap((state) => state.errors)).toEqual([
    "Agent relationships unavailable; unclassified conversations remain visible.",
  ]);
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === "antigravity_recent")).toMatchObject({
    agentClassification: { kind: "unresolved" },
  });
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === "shared")).toMatchObject({
    agentClassification: { kind: "root" },
  });
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === "claude_recent")).toMatchObject({
    agentClassification: { kind: "root" },
  });
});
