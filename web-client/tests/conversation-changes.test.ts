import { afterEach, expect, test } from "bun:test";
import { RpcError } from "../src/gateway";
import {
  decodeEditsReview,
  diffHunks,
  readEdits,
  reviewAnchor,
  reviewCommentsPrompt,
  reviewLines,
} from "../src/workspace/conversation-changes";
import {
  applyMarkChange,
  decodeConversationMarks,
  decodeMarkChange,
} from "../src/workspace/conversation-marks";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);
const patch = "@@ -4,2 +4,2 @@\n-old\r\n+new\n same\n\\ No newline at end of file\n";
const review = {
  complete: true,
  checkouts: ["/repo", "/notes"],
  files: [
    {
      path: "a.ts",
      checkout: 0,
      kind: "edited",
      lines: { additions: 1, deletions: 1 },
      hasPatch: true,
      patch,
      replacedInvalidUtf8: false,
    },
    {
      path: "large.txt",
      checkout: 1,
      kind: "added",
      hasPatch: false,
      patch: "",
      omitted: "tooLarge",
      replacedInvalidUtf8: false,
    },
  ],
  unlistedFiles: 0,
  capturedAtMs: 1_767_225_600_000,
};

test("hunks number each side, keep a missing final newline and read content that looks like a header", () => {
  expect(diffHunks(patch)).toEqual([
    {
      offset: 0,
      oldStart: 4,
      oldCount: 2,
      lines: [
        { offset: 16, text: "old", kind: "deletion", oldNumber: 4 },
        { offset: 22, text: "new", kind: "addition", newNumber: 4 },
        { offset: 27, text: "same", kind: "context", oldNumber: 5, newNumber: 5, lacksFinalNewline: true },
      ],
    },
  ]);
  const disguised = diffHunks("@@ -1,1 +1,2 @@\n--- a/x\n+++ b/x\n+@@ -1,1 +1,1 @@\n");
  expect(disguised.map((hunk) => hunk.lines.map((line) => line.text))).toEqual([
    ["-- a/x", "++ b/x", "@@ -1,1 +1,1 @@"],
  ]);
});

test("a review names each file's checkout and leaves totals out while something is uncounted", () => {
  const read = decodeEditsReview(review);
  expect(read.files.map(({ checkout, path, omitted }) => [checkout, path, omitted])).toEqual([
    ["/repo", "a.ts", undefined],
    ["/notes", "large.txt", "tooLarge"],
  ]);
  expect(reviewLines(read)).toEqual({ additions: 1, deletions: 1 });
  expect(reviewLines({ ...read, complete: false })).toBeUndefined();
  expect(reviewLines({ ...read, unlistedFiles: 1 })).toBeUndefined();
  expect(() => decodeEditsReview({ ...review, checkouts: ["/repo"] })).toThrow("checkout");
  expect(() => decodeEditsReview({ ...review, complete: undefined })).toThrow();
});

test("one read asks for the turn or the whole chat, and only an older host is told to update", async () => {
  const calls: Record<string, unknown>[] = [];
  let failure: Error | undefined;
  const reader = {
    request: async (method: string, params: Record<string, unknown>) => {
      if (failure) throw failure;
      calls.push({ method, ...params });
      return review;
    },
  };
  const signal = new AbortController().signal;
  await readEdits(reader, "chat", "turn-7", signal);
  await readEdits(reader, "chat", undefined, signal);
  expect(calls).toEqual([
    { method: "edits/read", threadId: "chat", turnId: "turn-7" },
    { method: "edits/read", threadId: "chat" },
  ]);
  failure = new RpcError("Method not found", -32601);
  await expect(readEdits(reader, "chat", undefined, signal)).rejects.toThrow(
    "Update RemoteCoder on this host",
  );
  failure = new RpcError("busy", -32001);
  await expect(readEdits(reader, "chat", undefined, signal)).rejects.toThrow("busy");
});

test("comments become one prompt grouped by checkout, in file order, without unwritten drafts", () => {
  const [file] = decodeEditsReview(review).files;
  const [removed, added] = diffHunks(patch)[0]?.lines ?? [];
  if (!file || !removed || !added) throw new Error("Missing lines");
  const at = (path: string, checkout = "/repo") => ({ ...file, path, checkout });
  expect(
    reviewCommentsPrompt([
      { anchor: reviewAnchor(at("b.ts"), added), text: "Second" },
      { anchor: reviewAnchor(at("a.ts"), removed), text: " Keep this check " },
      { anchor: { ...reviewAnchor(at("c.ts", "/notes"), added), excerpt: "x".repeat(210) }, text: "Long" },
      { anchor: reviewAnchor(at("d.ts"), added), text: "  " },
    ]),
  ).toBe(
    `Review comments on your changes in /notes:\n\nc.ts:4\n> + ${"x".repeat(200)}…\nLong\n\nReview comments on your changes in /repo:\n\na.ts:4 (removed line)\n> - old\nKeep this check\n\nb.ts:4\n> + new\nSecond`,
  );
  expect(reviewCommentsPrompt([{ anchor: reviewAnchor(file, added), text: "" }])).toBeUndefined();
});

test("a saved comparison choice is read, sent once and ignored", () => {
  const marks = decodeConversationMarks({
    schemaVersion: 6,
    revision: 7,
    readBaseline: 0,
    defaultChangesView: { kind: "lastTurn" },
    threads: { t: { revision: 7, markedUnread: true, changesView: { kind: "git", source: "staged" } } },
  });
  const saved = decodeMarkChange({ op: "setChangesView", threadId: "t", view: { kind: "lastTurn" } });
  expect(saved).toEqual({ op: "setChangesView", threadId: "t" });
  expect(applyMarkChange(marks, saved)).toEqual(marks);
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

test("unsent review comments stay with their conversation until another review writes its own", async () => {
  const { workspace } = await setup();
  const first = { hostId: "mini", threadId: "shared" };
  const second = { hostId: "mini", threadId: "other" };
  const note = {
    anchor: { checkout: "/r", path: "a.ts", side: "addition" as const, line: 1, excerpt: "x" },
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
