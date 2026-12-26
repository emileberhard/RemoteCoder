import { describe, expect, test } from "bun:test";
import type { Item, VisualPublication } from "../src/protocol/boundary";
import { type Agent, buildAgentRoster, parseAgents } from "../src/ui/agents/agent-roster";
import { buildVisualCatalog } from "../src/ui/chat/visual/visual-list";
import type { Row } from "../src/workspace/conversation-session";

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
