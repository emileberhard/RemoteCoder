import { expect, test } from "bun:test";
import { type Item, item } from "../src/protocol/boundary";
import { compactionPhase, compactionTitle } from "../src/ui/chat/transcript/compaction";
import { timelineSegments } from "../src/ui/chat/transcript/timeline-segments";
import type { Row, TurnStatus } from "../src/workspace/conversation-session";

const transcriptRow = (item: Item, turnId: string, isComplete?: boolean): Row => ({
  steer: false,
  bytes: 0,
  revision: 0,
  entry: {
    turnId,
    isComplete,
    startedAtMs: 0,
    completedAtMs: 0,
    item,
  },
});
const row = (isComplete?: boolean, id = "c", turnId = "t") =>
  transcriptRow({ type: "contextCompaction", id }, turnId, isComplete);
const phase = (
  isComplete: boolean | undefined,
  activeTurnId: string | null | undefined,
  status?: TurnStatus,
  newer: string | null = null,
) => compactionPhase(row(isComplete), { activeTurnId, turns: new Map(status ? [["t", status]] : []), newer });

test("the compaction divider follows its item and turn state", () => {
  expect(phase(true, undefined)).toEqual({ kind: "completed" });
  expect(phase(undefined, undefined)).toEqual({ kind: "completed" });
  expect(phase(false, "t")).toEqual({ kind: "running" });
  expect(phase(false, null, { status: "failed", error: "Out of context", observedLive: true })).toEqual({
    kind: "failed",
    message: "Out of context",
  });
  expect(phase(false, null, { status: "failed", observedLive: false })).toEqual({
    kind: "failed",
    message: "Compaction failed. Try again.",
  });
  expect(phase(false, null, { status: "interrupted", observedLive: true })).toEqual({ kind: "interrupted" });
  expect(phase(false, null, { status: "completed", observedLive: true })).toEqual({
    kind: "unconfirmed",
    statusKnown: true,
  });
  expect(phase(false, undefined)).toEqual({ kind: "unconfirmed", statusKnown: false });
  expect(phase(false, null)).toEqual({ kind: "unconfirmed", statusKnown: false });
  expect(
    [
      { kind: "running" },
      { kind: "completed" },
      { kind: "interrupted" },
      { kind: "failed", message: "" },
      { kind: "unconfirmed", statusKnown: false },
    ].map((value) => compactionTitle(value as Parameters<typeof compactionTitle>[0])),
  ).toEqual([
    "Compacting context…",
    "Context compacted",
    "Compaction stopped",
    "Couldn’t compact context",
    "Compaction status unavailable",
  ]);
});

test("an older page keeps the unresolved divider without claiming it is still running", () => {
  expect(phase(false, "t", undefined, "next")).toEqual({ kind: "unconfirmed", statusKnown: true });
  expect(phase(false, null, { status: "interrupted", observedLive: true }, "next")).toEqual({
    kind: "interrupted",
  });
  expect(phase(false, null, { status: "failed", error: "Out of context", observedLive: true }, "next")).toEqual({
    kind: "failed",
    message: "Out of context",
  });
});

test("a retry preserves completed dividers and joins work across the superseded attempt", () => {
  const screenshot = (id: string) =>
    transcriptRow(
      item({
        type: "mcpToolCall",
        id,
        server: "browser",
        tool: "capture",
        status: "completed",
        rcMedia: [{ path: `/${id}.png`, mimeType: "image/png" }],
      }),
      "t",
      true,
    );
  const earlier = row(false, "stopped", "earlier-turn");
  const legacy = row(undefined, "legacy");
  const completed = row(true, "completed");
  const before = screenshot("before");
  const unfinished = row(false, "unfinished");
  const after = screenshot("after");
  const retry = row(false, "retry");
  const rows = [earlier, legacy, completed, before, unfinished, after];
  const visibleRows = (source: Row[]) =>
    timelineSegments(source, true).flatMap((segment) => (segment.kind === "row" ? [segment.row] : []));
  expect(visibleRows(rows)).toEqual([earlier, legacy, completed, unfinished]);
  expect(timelineSegments([...rows, retry], true)).toMatchObject([
    { kind: "row", row: earlier, reply: false },
    { kind: "row", row: legacy, reply: false },
    { kind: "row", row: completed, reply: false },
    { kind: "timeline", rows: [before, after], live: false },
    {
      kind: "photos",
      group: {
        id: "t:completed",
        turnId: "t",
        photos: [{ itemId: "before" }, { itemId: "after" }],
      },
    },
    { kind: "row", row: retry, reply: false },
    { kind: "timeline", rows: [], live: true },
  ]);
  const finishedRetry = row(true, "retry");
  expect(visibleRows([...rows, finishedRetry])).toEqual([earlier, legacy, completed, finishedRetry]);
});
