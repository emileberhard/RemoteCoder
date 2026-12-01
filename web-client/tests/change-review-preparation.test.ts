import { expect, test } from "bun:test";
import { prepareReviewFiles, wordChange } from "../src/ui/chat/changes/change-review-preparation";

const modified =
  "diff --git a/src/a.ts b/src/a.ts\n--- a/src/a.ts\n+++ b/src/a.ts\n@@ -10,3 +10,3 @@ function run() {\n const a = 1;\n-const total = price * count;\n+const total = price * quantity;\n end();\n@@ -40,2 +40,2 @@\n-x\n+y\n z\n\\ No newline at end of file\n";

test("rows carry native gaps, a line's final-newline mark and word emphasis on paired lines", () => {
  const [file] = prepareReviewFiles([{ patch: modified, path: "src/a.ts" }]);
  expect(file?.status).toEqual({ kind: "modified" });
  const gaps = file?.rows.filter((row) => row.kind === "gap");
  expect(gaps).toEqual([
    { kind: "gap", key: expect.any(Number), hidden: 9, section: "function run() {" },
    { kind: "gap", key: expect.any(Number), hidden: 27, section: "" },
  ]);
  const lines = file?.rows.flatMap((row) => (row.kind === "line" ? [row] : [])) ?? [];
  expect(lines.find((row) => row.line.kind === "addition")?.html).toContain("<mark>quantity</mark>");
  expect(lines.find((row) => row.line.kind === "deletion")?.html).toContain("<mark>count</mark>");
  expect(lines.at(-1)?.lacksFinalNewline).toBe(true);
});

test("headers classify added, deleted, renamed, conflicted and binary files", () => {
  const files = prepareReviewFiles([
    { patch: "diff --git a/n b/n\nnew file mode 100644\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+x\n" },
    { patch: "diff --git a/d b/d\ndeleted file mode 100644\n" },
    { patch: "diff --git a/o b/r\nsimilarity index 100%\nrename from o\nrename to r\n" },
    { patch: "* Unmerged path c.ts\n" },
    { patch: "diff --git a/i.png b/i.png\nBinary files a/i.png and b/i.png differ\n" },
  ]);
  expect(files.map((file) => file.status.kind)).toEqual([
    "added",
    "deleted",
    "renamed",
    "modified",
    "modified",
  ]);
  expect(files[0]?.rows.some((row) => row.kind === "gap")).toBe(false);
  expect(files[2]?.status).toEqual({ kind: "renamed", from: "o" });
  expect(files[3]?.conflict).toBe(true);
  expect(files[4]?.binary).toBe(true);
});

test("files past the line budget are read for their header only", () => {
  const files = prepareReviewFiles(
    [
      { patch: modified, path: "a.ts" },
      { patch: modified, path: "b.ts" },
    ],
    5,
  );
  expect(files[0]?.overBudget).toBe(false);
  expect(files[1]).toMatchObject({ overBudget: true, rows: [] });
});

test("word changes need shared context and escape the line's HTML", () => {
  expect(wordChange("abc", "xyz")).toBeUndefined();
  expect(wordChange("a <b> c", "a <i> c")?.new).toEqual(["a <", "i", "> c"]);
  const [file] = prepareReviewFiles([{ patch: "@@ -1 +1 @@\n-<b>\n+<i>\n" }]);
  expect(file?.rows.map((row) => (row.kind === "line" ? row.html : ""))).toEqual([
    "&lt;<mark>b</mark>&gt;",
    "&lt;<mark>i</mark>&gt;",
  ]);
});
