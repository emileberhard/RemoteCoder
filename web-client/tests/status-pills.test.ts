import { describe, expect, test } from "bun:test";
import type { Item, VisualPublication } from "../src/protocol/boundary";
import { type Agent, buildAgentRoster, parseAgents } from "../src/ui/agents/agent-roster";
import { readAgentRoster } from "../src/ui/agents/use-agent-roster";
import { buildVisualCatalog } from "../src/ui/chat/visual/visual-list";
import type { Row } from "../src/workspace/conversation-session";
import { Workspace } from "../src/workspace/workspace";
import { Harness, header, host } from "./fixtures/workspace";

const visualRow = (
  id: string,
  turnId: string,
  visual: VisualPublication,
  type: "mcpToolCall" | "dynamicToolCall" = "mcpToolCall",
): Row => ({
  steer: false,
  bytes: 100,
  revision: 1,
  entry: {
    turnId,
    startedAtMs: null,
    completedAtMs: null,
    item:
      type === "mcpToolCall"
        ? ({
            type: "mcpToolCall",
            id,
            server: "remotecoder",
            tool: "publish_visual",
            status: "completed",
            arguments: {},
            result: null,
            error: null,
            durationMs: null,
            rcVisual: visual,
          } as Item)
        : ({
            type: "dynamicToolCall",
            id,
            tool: "publish_visual",
            status: "completed",
            arguments: {},
            contentItems: null,
            success: true,
            durationMs: null,
            rcVisual: visual,
          } as Item),
  },
});

const textRow = (id: string, turnId: string): Row => ({
  steer: false,
  bytes: 50,
  revision: 1,
  entry: {
    turnId,
    startedAtMs: null,
    completedAtMs: null,
    item: {
      type: "agentMessage",
      id,
      text: "hello",
      phase: null,
      memoryCitation: null,
      delivery: null,
      questions: null,
    },
  },
});

const makeAgent = (
  id: string,
  state: string,
  options: { parentId?: string; lastActiveAt?: number } = {},
): Agent => {
  const parsed = parseAgents({
    revision: "1",
    warnings: [],
    agents: [
      {
        id,
        title: id,
        provider: "codex",
        ownerThreadId: "root",
        threadId: id,
        parentId: options.parentId ?? null,
        state,
        source: "native",
        lastActiveAt: options.lastActiveAt ?? null,
        capabilities: {
          inspect: false,
          openConversation: true,
          message: false,
          continueWork: false,
          stop: state === "working",
          askParent: false,
        },
      },
    ],
  }).agents[0];
  if (!parsed) throw new Error("Missing parsed agent");
  return parsed;
};

describe("visual catalog projection", () => {
  test("groups distinct titles newest publication first and tracks version counts", () => {
    const digest = "a".repeat(64);
    const digest2 = "b".repeat(64);
    const digest3 = "c".repeat(64);
    const rows: Row[] = [
      textRow("m1", "t1"),
      visualRow("v1", "t1", { title: "Plan", digest }),
      visualRow("v2", "t1", { title: "Metrics", digest: digest2 }, "dynamicToolCall"),
      visualRow("v3", "t2", { title: "Plan", digest: digest3 }),
    ];
    const catalog = buildVisualCatalog(rows, true);
    expect(catalog.isComplete).toBe(true);
    expect(buildVisualCatalog(rows, false).isComplete).toBe(false);
    expect(catalog.visuals).toEqual([
      { title: "Plan", latestDigest: digest3, versionCount: 2, versions: [digest, digest3] },
      { title: "Metrics", latestDigest: digest2, versionCount: 1, versions: [digest2] },
    ]);
  });
});

describe("agent roster projection", () => {
  test("a remote child opens its verified parent’s roster with local siblings and its own direct agents", async () => {
    const parentId = "48990f74-9f31-45c2-b909-ff90bf3aab1d";
    const childId = "ce6729d7-856a-4c41-9c44-c4aa7ebe73ac";
    const parent = { hostId: parentId, threadId: "shared" };
    const child = { hostId: "second", threadId: "child" };
    const remote = {
      ...makeAgent("child", "working"),
      ownerHostId: childId,
      jobId: "job",
      parent,
      ownerThreadId: "shared",
    };
    const intent = { ...remote, id: "job", kind: "remote_intent", threadId: null, state: "unknown" };
    const sibling = {
      ...makeAgent("sibling", "completed"),
      ownerHostId: parentId,
      parent,
      ownerThreadId: "shared",
    };
    const direct = { ...makeAgent("direct", "working"), ownerHostId: childId, ownerThreadId: "child" };
    const requests: unknown[] = [];
    let wrongParent = false;
    const workspace = new Workspace((configuration, event) => {
      const harness = new Harness(event);
      const first = configuration.id === "first";
      harness.handler = (method, params) => {
        if (method === "host/info") return { hostId: first ? parentId : childId };
        if (method === "thread/read")
          return {
            thread: {
              ...header(String(params.threadId)),
              ...(!first && params.threadId === "child" ? { parent } : {}),
            },
          };
        if (method === "conversation/agents/list") {
          requests.push([configuration.id, params]);
          const agents =
            params.threadId === "shared"
              ? [intent, sibling]
              : params.threadId === "child"
                ? [direct]
                : !first
                  ? [remote]
                  : [];
          return {
            revision: "1",
            warnings: [],
            agents: wrongParent && !first ? [{ ...remote, parent: { ...parent, hostId: childId } }] : agents,
          };
        }
      };
      return harness;
    });
    try {
      workspace.configureHosts([host("first"), host("second")]);
      await workspace.selectConversation(child);
      const address = workspace.selectedAgentParent;
      expect(address).toEqual({ hostId: "first", threadId: "shared" });
      if (!address) throw new Error("Missing verified parent");
      const signal = new AbortController().signal;
      const family = await readAgentRoster(workspace, address, signal);
      expect(requests).toEqual([
        ["first", { threadId: "shared" }],
        ["second", { protocol: 1, parent }],
      ]);
      expect(family.roster.active.map((agent) => agent.threadId)).toEqual(["child"]);
      expect(family.roster.done.map((agent) => agent.threadId)).toEqual(["sibling"]);
      expect(workspace.agentTarget(address, remote.ownerHostId)?.hostId).toBe("second");
      expect(workspace.agentTarget(address, childId, "another-account")).toBeUndefined();
      expect(
        (await readAgentRoster(workspace, child, signal)).roster.active.map((agent) => agent.id),
      ).toEqual(["direct"]);
      wrongParent = true;
      const partial = await readAgentRoster(workspace, address, signal);
      expect(partial.roster.active.map((agent) => agent.threadId)).toEqual([undefined]);
      expect(partial.roster.done.map((agent) => agent.threadId)).toEqual(["sibling"]);
      expect(partial.coverage.map((host) => host.state)).toEqual(["unavailable"]);
      await workspace.returnToAgentParent();
      expect(workspace.getSnapshot().selected).toEqual(address);
    } finally {
      workspace.dispose();
    }
  });

  test("splits direct children into Active and Done newest first and excludes removed", () => {
    const roster = buildAgentRoster([
      makeAgent("old-done", "completed", { lastActiveAt: 10 }),
      makeAgent("waiting", "waiting", { lastActiveAt: 20 }),
      makeAgent("unknown-time", "unknown"),
      makeAgent("failed", "failed", { lastActiveAt: 40 }),
      makeAgent("working", "working", { lastActiveAt: 30 }),
      makeAgent("stopped", "interrupted", { lastActiveAt: 40 }),
      makeAgent("removed", "removed", { lastActiveAt: 50 }),
    ]);
    expect(roster.active.map((agent) => agent.id)).toEqual(["working", "waiting", "unknown-time"]);
    expect(roster.done.map((agent) => agent.id)).toEqual(["failed", "stopped", "old-done"]);
    expect(roster.count).toBe(6);
    expect(roster.activeCount).toBe(3);
    expect(roster.workingCount).toBe(1);
    expect(roster.isWorking).toBe(true);
  });

  test("keeps descendants out of their grandparent roster while preserving orphans and self-cycles", () => {
    const roster = buildAgentRoster([
      makeAgent("child", "working", { lastActiveAt: 2 }),
      makeAgent("grandchild", "working", { parentId: "child", lastActiveAt: 3 }),
      makeAgent("orphan", "completed", { parentId: "unlisted", lastActiveAt: 1 }),
      makeAgent("cycle", "completed", { parentId: "cycle", lastActiveAt: 0 }),
    ]);
    expect(roster.active.map((agent) => agent.id)).toEqual(["child"]);
    expect(roster.done.map((agent) => agent.id)).toEqual(["orphan", "cycle"]);
  });
});
