import { afterEach, expect, test } from "bun:test";
import { Workspace } from "../src/workspace/workspace";
import {
  cleanupWorkspaces,
  Harness,
  header,
  host,
  MemoryStorage,
  model,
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

test("an opted-in gateway lists Gemini history, offers Gemini and starts it without Codex-only fields", async () => {
  let gateway: Harness | undefined;
  const workspace = new Workspace((_host, event) => (gateway = new Harness(event)), new MemoryStorage());
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  if (!gateway) throw new Error("Missing gateway");
  const harness = gateway;
  harness.handler = (method) => {
    if (method === "model/list") return { data: [model, gemini], nextCursor: null };
    if (method === "antigravity/thread/list") return { data: [header("antigravity_old")], nextCursor: null };
    if (method === "thread/start") return { thread: header(`antigravity_${crypto.randomUUID()}`) };
  };
  harness.emit("daemon/ready", { capabilities: { antigravity: true }, antigravity: status });
  await workspace.refreshHost("mini");
  expect(harness.calls.some((call) => call.method === "antigravity/thread/list")).toBe(true);
  const choice = workspace.choices().find((choice) => choice.provider === "antigravity");
  expect(choice).toMatchObject({ name: "Gemini 4 Neon · Antigravity", fast: false, ultrafast: false });
  expect(workspace.getSnapshot().geminiUsage?.account).toMatchObject({
    title: "mini",
    plan: "Google AI Pro",
  });
  await workspace.chooseModel(choice);
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  const start = harness.calls.find((call) => call.method === "thread/start")?.params;
  expect(start?.provider).toBe("antigravity");
  expect(start).not.toHaveProperty("acceptProviderFallback");
  expect(start).not.toHaveProperty("serviceTier");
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

test("Gemini history reaches the drawer when the gateway reports Gemini after the first history read began", async () => {
  let gateway: Harness | undefined;
  const workspace = new Workspace((_host, event) => (gateway = new Harness(event)), new MemoryStorage());
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  if (!gateway) throw new Error("Missing gateway");
  const harness = gateway;
  harness.handler = (method, params) => {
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
  expect(workspace.conversationDrawer.hostStates.flatMap((state) => state.errors)).toEqual([]);
});
