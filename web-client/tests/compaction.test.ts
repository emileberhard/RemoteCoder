import { expect, test } from "bun:test";
import type { Item } from "../src/protocol/boundary";
import { compactionPhase, compactionTitle } from "../src/ui/chat/transcript/compaction";
import type { Row, TurnStatus } from "../src/workspace/conversation-session";

const row = (isComplete: boolean): Row => ({
  steer: false,
  bytes: 0,
  revision: 0,
  entry: {
    turnId: "t",
    isComplete,
    startedAtMs: 0,
    completedAtMs: 0,
    item: { type: "contextCompaction", id: "c" } as Item,
  },
});
const phase = (isComplete: boolean, activeTurnId: string | null | undefined, status?: TurnStatus) =>
  compactionPhase(row(isComplete), { activeTurnId, turns: new Map(status ? [["t", status]] : []) });

test("the compaction divider follows its item and turn state", () => {
  expect(phase(true, undefined)).toEqual({ kind: "completed" });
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
