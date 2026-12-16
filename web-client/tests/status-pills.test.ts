import { describe, expect, test } from "bun:test";
import type { Item, VisualPublication } from "../src/protocol/boundary";
import { type Agent, agentIdentityTone, buildAgentRoster, parseAgents } from "../src/ui/agents/agent-roster";
import { buildVisualCatalog } from "../src/ui/chat/visual/visual-list";
import {
  decodeChangeSummary,
  decodeTurnChangesPill,
  isChangesPillVisible,
  readChangesPillContent,
} from "../src/workspace/conversation-changes";
import { decodeConversationMarks, selectedChangesView } from "../src/workspace/conversation-marks";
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
    expect(catalog.visuals).toEqual([
      { title: "Plan", latestDigest: digest3, versionCount: 2, versions: [digest, digest3] },
      { title: "Metrics", latestDigest: digest2, versionCount: 1, versions: [digest2] },
    ]);
  });

  test("preserves incomplete window coverage flag", () => {
    const digest = "d".repeat(64);
    const catalog = buildVisualCatalog([visualRow("v1", "t1", { title: "Diagram", digest })], false);
    expect(catalog.isComplete).toBe(false);
    expect(catalog.visuals).toHaveLength(1);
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

  test("maps identity keys deterministically to one of the palette tones", () => {
    const tone = agentIdentityTone("thread-123");
    expect(agentIdentityTone("thread-123")).toBe(tone);
    expect(["blue", "green", "purple", "pink", "teal", "indigo"]).toContain(tone);
  });
});

describe("changes pill summary projection", () => {
  const file = (
    additions: number,
    deletions: number,
    patch = "diff --git a/a.ts b/a.ts\n@@ -1 +1 @@\n-a\n+b\n",
  ) => ({
    patch,
    additions,
    deletions,
    replacedInvalidUtf8: false,
  });

  test("sums totals across checkouts and clears line totals when any checkout or file count is unknown", () => {
    const summary = decodeChangeSummary({
      workedIn: [
        {
          root: "/repo-a",
          status: "ready",
          snapshot: {
            source: "branch",
            root: "/repo-a",
            files: [file(10, 4)],
            unlistedFiles: 0,
            complete: true,
          },
        },
        {
          root: "/repo-b",
          status: "ready",
          snapshot: {
            source: "uncommitted",
            root: "/repo-b",
            files: [file(2, 1)],
            unlistedFiles: 0,
            complete: true,
          },
        },
      ],
      inFolder: [],
      complete: true,
    });
    expect(summary.primary).toBe("/repo-a");
    expect(summary.totals).toEqual({ files: 2, lines: { additions: 12, deletions: 5 } });

    const partial = decodeChangeSummary({
      workedIn: [
        {
          root: "/repo-a",
          status: "ready",
          snapshot: {
            source: "branch",
            root: "/repo-a",
            files: [file(10, 4)],
            unlistedFiles: 0,
            complete: true,
          },
        },
        { root: "/repo-b", status: "failed" },
      ],
      inFolder: [],
      complete: false,
    });
    expect(partial.totals).toEqual({ files: 1 });
  });

  test("hides Branch at zero while keeping explicit views visible", () => {
    expect(
      isChangesPillVisible({
        view: undefined,
        count: { kind: "known", totals: { files: 0, lines: { additions: 0, deletions: 0 } } },
      }),
    ).toBe(false);
    expect(
      isChangesPillVisible({
        view: undefined,
        count: { kind: "known", totals: { files: 1, lines: { additions: 3, deletions: 0 } } },
      }),
    ).toBe(true);
    expect(
      isChangesPillVisible({
        view: { kind: "git", source: "uncommitted" },
        label: "Uncommitted",
        count: { kind: "known", totals: { files: 0, lines: { additions: 0, deletions: 0 } } },
      }),
    ).toBe(true);
  });

  test("decodes turn-based pill outcomes and forwards exact RPC params", async () => {
    const now = new Date("2026-12-01T14:30:00Z");
    expect(
      decodeTurnChangesPill({ status: "noRecentEdits", complete: false }, { kind: "lastTurn" }, now),
    ).toEqual({
      view: { kind: "lastTurn" },
      label: "Last Turn",
      count: { kind: "unknown" },
    });
    expect(
      decodeTurnChangesPill(
        { status: "anchorMissing", complete: true },
        { kind: "since", turnId: "t1", boundary: "end" },
        now,
      ),
    ).toEqual({
      view: { kind: "since", turnId: "t1", boundary: "end" },
      label: "Since",
      count: { kind: "startMissing" },
    });
    expect(
      decodeTurnChangesPill(
        {
          status: "ready",
          since: { turnId: "t1", boundary: "end", atMs: null },
          turns: 0,
          files: [],
          unlistedFiles: 0,
          complete: true,
        },
        { kind: "since", turnId: "t1", boundary: "end" },
        now,
      ),
    ).toMatchObject({
      label: "Since Now",
      count: { kind: "known", totals: { files: 0, lines: { additions: 0, deletions: 0 } } },
    });

    const calls: { method: string; params: Record<string, unknown> }[] = [];
    const reader = {
      request: async (method: string, params: Record<string, unknown>) => {
        calls.push({ method, params });
        if (method === "changes/turn") return { status: "noRecentEdits", complete: true };
        return { workedIn: [], inFolder: [], complete: true };
      },
    };
    const signal = new AbortController().signal;
    const marks = decodeConversationMarks({
      schemaVersion: 6,
      revision: 1,
      readBaseline: 0,
      defaultChangesView: { kind: "lastTurn" },
      threads: { "t-2": { revision: 1, changesView: { kind: "git", source: "branch" } } },
    });
    const content = await readChangesPillContent(
      reader,
      "t-1",
      "/repo",
      selectedChangesView(marks, "t-1"),
      signal,
    );
    expect(content && isChangesPillVisible(content)).toBe(true);
    await readChangesPillContent(reader, "t-2", "/repo", selectedChangesView(marks, "t-2"), signal);
    await readChangesPillContent(reader, "t-1", "/repo", { kind: "git", source: "staged" }, signal);
    expect(calls).toEqual([
      { method: "changes/turn", params: { threadId: "t-1" } },
      { method: "changes/summary", params: { threadId: "t-2", directory: "/repo" } },
      { method: "changes/summary", params: { threadId: "t-1", directory: "/repo", source: "staged" } },
    ]);
  });
});
