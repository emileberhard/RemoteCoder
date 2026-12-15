import { afterEach, expect, test } from "bun:test";
import {
  changeDetail,
  changeNotices,
  changesStartPoints,
  decodeChangeRead,
  diffLines,
  gitPath,
  patchPath,
  readConversationChanges,
  readReplyChanges,
  reviewAnchor,
  reviewAnchorKey,
  reviewCommentsPrompt,
} from "../src/workspace/conversation-changes";
import { applyMarkChange, decodeConversationMarks } from "../src/workspace/conversation-marks";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);
const patch =
  'diff --git "a/space\\t\\303\\245.ts" "b/space\\t\\303\\245.ts"\n--- "a/space\\t\\303\\245.ts"\n+++ "b/space\\t\\303\\245.ts"\n@@ -4,2 +4,2 @@\n-old\n+new\n same\n\\ No newline at end of file\n';
const file = { patch, additions: 1, deletions: 1, replacedInvalidUtf8: false };
const ready = {
  status: "ready",
  snapshot: { root: "/repo", files: [file], complete: true, unlistedFiles: 0 },
};

test("patch paths and line anchors preserve Git quoting, UTF-8 and removed line coordinates", () => {
  expect(gitPath('"space\\t\\303\\245.ts"')).toBe("space\tå.ts");
  expect(patchPath(patch)).toBe("space\tå.ts");
  expect(patchPath("diff --git a/old.ts b/new.ts\nrename from old.ts\nrename to new.ts\n")).toBe("new.ts");
  expect(
    patchPath("diff --git a/file with spaces b/file with spaces\nold mode 100644\nnew mode 100755\n"),
  ).toBe("file with spaces");
  const lines = diffLines(patch);
  expect(lines.find((line) => line.kind === "deletion")).toMatchObject({ oldNumber: 4, text: "old" });
  expect(lines.find((line) => line.kind === "addition")).toMatchObject({ newNumber: 4, text: "new" });
  expect(lines.find((line) => line.kind === "context")).toMatchObject({
    oldNumber: 5,
    newNumber: 5,
    text: "same",
  });
  expect(new Set(lines.map((line) => line.offset)).size).toBe(lines.length);
});

test("combined patches retain first-parent and result coordinates without inventing deleted-line positions", () => {
  const lines = diffLines(
    "diff --cc file.ts\n@@@ -1,2 -1,2 +1,3 @@@\n--old\n -other parent\n++new\n  same\n",
  );
  expect(lines[2]).toMatchObject({ kind: "deletion", oldNumber: 1, text: "old" });
  expect(lines[3]?.oldNumber).toBeUndefined();
  expect(lines[4]).toMatchObject({ kind: "addition", newNumber: 1, text: "new" });
  expect(lines[5]).toMatchObject({ kind: "context", oldNumber: 2, newNumber: 2 });
});

test("change reads retain incomplete coverage and quote review comments against the captured checkout and comparison", () => {
  const read = decodeChangeRead(ready, "Branch");
  if (read.status !== "ready" || !read.files[0]) throw new Error("Missing parsed patch");
  const line = diffLines(patch).find((line) => line.kind === "deletion");
  if (!line) throw new Error("Missing removed line");
  const anchor = reviewAnchor(read.files[0], line, "Last Turn (turn-7)");
  if (!anchor) throw new Error("Missing anchor");
  expect(reviewCommentsPrompt([{ anchor, text: " Keep this check " }])).toBe(
    "Review comments on Last Turn (turn-7) in /repo:\n\nspace\tå.ts:4 (removed line)\n> - old\nKeep this check",
  );
  expect(decodeChangeRead({ status: "noRecentEdits", complete: false }, "Last Turn")).toEqual({
    status: "noRecentEdits",
    complete: false,
  });
  expect(() =>
    decodeChangeRead({ ...ready, snapshot: { ...ready.snapshot, complete: undefined } }, "Branch"),
  ).toThrow("coverage");
  expect(() =>
    decodeChangeRead({ ...ready, snapshot: { ...ready.snapshot, root: undefined } }, "Branch"),
  ).toThrow();
});

test("the browser uses native change endpoints and falls back only when the branch comparison has no base", async () => {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const reader = {
    request: async (method: string, params: Record<string, unknown>) => {
      calls.push({ method, params });
      return params.source === "branch" ? { status: "unavailable", reason: "noMergeBase" } : ready;
    },
  };
  const signal = new AbortController().signal;
  expect(await readConversationChanges(reader, "exact-thread", "/repo", undefined, signal)).toMatchObject({
    status: "ready",
    label: "Uncommitted",
  });
  expect(calls.map((call) => call.params.source)).toEqual(["branch", "uncommitted"]);
  calls.length = 0;
  await readConversationChanges(
    reader,
    "exact-thread",
    "/repo",
    { kind: "since", turnId: "turn-7", boundary: "end" },
    signal,
  );
  expect(calls).toEqual([
    {
      method: "changes/turn",
      params: { threadId: "exact-thread", since: { turnId: "turn-7", boundary: "end" } },
    },
  ]);
});

test("native changes views survive marks projection without changing unread or pin state", () => {
  let marks = decodeConversationMarks({
    schemaVersion: 4,
    revision: 7,
    readBaseline: 0,
    threads: {
      t: {
        revision: 7,
        markedUnread: true,
        pinName: "Work",
        changesView: { kind: "since", turnId: "old", boundary: "end" },
      },
    },
  });
  expect(marks.threads.t?.changesView).toMatchObject({ turnId: "old" });
  marks = applyMarkChange(marks, { op: "setChangesView", threadId: "t", view: { kind: "lastTurn" } });
  expect(marks.threads.t).toMatchObject({
    markedUnread: true,
    pinName: "Work",
    changesView: { kind: "lastTurn" },
  });
  marks = applyMarkChange(marks, { op: "setChangesView", threadId: "t", view: null });
  expect(marks.threads.t?.changesView).toBeUndefined();
});

test("adding review comments preserves the exact conversation draft and refuses a changed destination", async () => {
  const { workspace } = await setup();
  const address = { hostId: "mini", threadId: "shared" };
  await workspace.selectConversation(address);
  workspace.updateDraft({ text: "My existing draft" });
  workspace.appendReviewComment(address, "Review this line");
  expect(workspace.draft.text).toBe("My existing draft\n\nReview this line");
  await workspace.selectConversation({ hostId: "mini", threadId: "other" });
  expect(() => workspace.appendReviewComment(address, "Wrong destination")).toThrow("reviewed conversation");
  expect(workspace.draft.text).not.toContain("Wrong destination");
});

test("turn reads keep their scope so the review can name later turns, commands and omitted agents", () => {
  const read = decodeChangeRead(
    {
      status: "ready",
      turn: { id: "turn-9", startedAtMs: 1_767_225_600_000, running: false, latest: false },
      files: [{ ...file, root: "/repo" }],
      unlistedFiles: 2,
      commands: 3,
      omittedAgents: 1,
      complete: true,
      capturedAtMs: 1_767_225_660_000,
    },
    "Last Turn",
  );
  if (read.status !== "ready") throw new Error("Expected a ready read");
  expect(read.scope).toEqual({
    kind: "conversation",
    window: { kind: "turn", id: "turn-9", startedAtMs: 1_767_225_600_000, running: false, latest: false },
    commands: 3,
    omittedAgents: 1,
  });
  expect(changeNotices(read)).toEqual([
    "Later turns made no edits.",
    "Also ran 3 commands; files they changed aren’t listed.",
    "Edits by 1 agent aren’t included.",
    "2 more files aren’t shown.",
  ]);
  const branch = decodeChangeRead(
    {
      ...ready,
      snapshot: { ...ready.snapshot, source: "branch", branch: "feat", base: "main", capturedAtMs: 0 },
    },
    "Branch",
  );
  if (branch.status !== "ready") throw new Error("Expected a ready read");
  expect(changeDetail(branch, (path) => path)?.startsWith("feat against main · /repo · ")).toBe(true);
  expect(decodeChangeRead({ status: "anchorMissing", complete: true }, "Since")).toEqual({
    status: "anchorMissing",
    complete: true,
  });
});

test("Start From lists the six latest distinct prompts by their first line", () => {
  const messages = Array.from({ length: 8 }, (_, index) => ({
    turnId: `turn-${index}`,
    text: `\n  Prompt ${index}  \nsecond line`,
    atMs: index,
  }));
  const points = changesStartPoints([
    ...messages,
    { turnId: "turn-7", text: "repeat", atMs: 9 },
    { turnId: "submission-1", text: "unsent", atMs: 10 },
  ]);
  expect(points.map((point) => point.turnId)).toEqual([
    "turn-7",
    "turn-6",
    "turn-5",
    "turn-4",
    "turn-3",
    "turn-2",
  ]);
  expect(points[1]?.preview).toBe("Prompt 6");
  expect(changesStartPoints([{ turnId: "t", text: "x".repeat(90) }])[0]?.preview).toBe(`${"x".repeat(80)}…`);
});

test("batched comments group by comparison and checkout and skip unwritten drafts", () => {
  const anchor = (comparison: string, root: string, path: string, line: number) => ({
    comparison,
    root,
    path,
    side: "new" as const,
    line,
    marker: "+" as const,
    excerpt: "x".repeat(210),
  });
  expect(
    reviewCommentsPrompt([
      { anchor: anchor("Branch", "/a", "one.ts", 1), text: "First" },
      { anchor: anchor("Last Turn", "/a", "two.ts", 2), text: "Second" },
      { anchor: anchor("Branch", "/a", "three.ts", 3), text: "Third" },
      { anchor: anchor("Branch", "/b", "four.ts", 4), text: "  " },
    ]),
  ).toBe(
    `Review comments on Branch in /a:\n\none.ts:1\n> + ${"x".repeat(200)}…\nFirst\n\nthree.ts:3\n> + ${"x".repeat(200)}…\nThird\n\nReview comments on Last Turn in /a:\n\ntwo.ts:2\n> + ${"x".repeat(200)}…\nSecond`,
  );
  expect(reviewCommentsPrompt([{ anchor: anchor("Branch", "/a", "one.ts", 1), text: "" }])).toBeUndefined();
});

test("unsent review comments stay with their conversation until another review writes its own", async () => {
  const { workspace } = await setup();
  const first = { hostId: "mini", threadId: "shared" };
  const second = { hostId: "mini", threadId: "other" };
  const note = {
    anchor: {
      comparison: "Branch",
      root: "/r",
      path: "a.ts",
      side: "new" as const,
      line: 1,
      marker: "+" as const,
      excerpt: "x",
    },
    text: "Check",
  };
  workspace.keepReviewNotes(first, [note]);
  expect(workspace.keptReviewNotes(second)).toEqual([]);
  workspace.keepReviewNotes(second, []);
  workspace.keepReviewNotes(second, [{ ...note, text: "" }]);
  expect(workspace.keptReviewNotes(first)).toEqual([note]);
  workspace.keepReviewNotes(second, [note]);
  expect(workspace.keptReviewNotes(first)).toEqual([]);
  workspace.keepReviewNotes(second, []);
  expect(workspace.keptReviewNotes(second)).toEqual([]);
});

test("reply review refuses other turns and separates identical lines from two edits", async () => {
  const signal = new AbortController().signal;
  const selection = { turnId: "original", title: "Retry", later: new Map() };
  const read = (id: string) =>
    readReplyChanges(
      {
        request: async (method, params) => {
          expect(method).toBe("changes/turn");
          expect(params).toEqual({ threadId: "thread", turnId: "original" });
          return {
            status: "ready",
            replyId: id,
            files: ["a", "b"].map((editId) => ({ ...file, editId, originalPath: "/repo/a", root: "/repo" })),
            complete: true,
            unlistedFiles: 0,
          };
        },
      },
      "thread",
      selection,
      signal,
    );
  await expect(read("later")).rejects.toThrow("this reply");
  const result = await read("original");
  const line = diffLines(patch).find((l) => l.kind === "addition");
  if (!line) throw new Error("Missing addition");
  const keys = result.files.map((file) => {
    const anchor = reviewAnchor(file, line, result.comparison);
    if (!anchor) throw new Error("Missing anchor");
    return reviewAnchorKey(anchor);
  });
  expect(new Set(keys).size).toBe(2);
  const first = result.files[0];
  if (!first) throw new Error("Missing file");
  const anchor = reviewAnchor(first, line, result.comparison);
  if (!anchor) throw new Error("Missing anchor");
  expect(reviewAnchorKey({ ...anchor, root: "/deleted", path: "other" })).toEqual(reviewAnchorKey(anchor));
  const prompt = reviewCommentsPrompt([{ anchor, text: "Why?" }]);
  expect(prompt).toContain("Retry");
  expect(prompt).toContain("edit 1 of 2");
  expect(prompt).not.toContain("original");
  expect(prompt).not.toContain("(edit a)");
  expect(changeDetail({ ...result, capturedAtMs: 1 }, (s) => s)).toBeUndefined();
  if (result.scope?.kind !== "conversation") throw new Error("Missing scope");
  expect(changeNotices({ ...result, scope: { ...result.scope, commands: 2 }, complete: false })).toEqual([
    "Some history couldn’t be read, so edits may be missing.",
  ]);
  expect(result.files.map((file) => file.editPosition)).toEqual(["Edit 1 of 2", "Edit 2 of 2"]);
});
