import { expect, test } from "bun:test";
import { prepareReviewFiles, wordChange } from "../src/ui/chat/changes/change-review-preparation";

const modified =
  "@@ -10,3 +10,3 @@\n const a = 1;\n-const total = price * count;\n+const total = price * quantity;\n end();\n@@ -40,2 +40,2 @@\n-x\n+y\n z\n";

test("rows carry native gaps and word emphasis on paired lines", () => {
  const [file, added] = prepareReviewFiles([
    { patch: modified, path: "src/a.ts" },
    { patch: "@@ -0,0 +1,1 @@\n+x\n", path: "n" },
  ]);
  expect(file?.rows.filter((row) => row.kind === "gap")).toEqual([
    { kind: "gap", key: expect.any(Number), hidden: 9 },
    { kind: "gap", key: expect.any(Number), hidden: 27 },
  ]);
  const lines = file?.rows.flatMap((row) => (row.kind === "line" ? [row] : [])) ?? [];
  expect(lines.find((row) => row.line.kind === "addition")?.html).toContain("<mark>quantity</mark>");
  expect(lines.find((row) => row.line.kind === "deletion")?.html).toContain("<mark>count</mark>");
  expect(added?.rows.map((row) => row.kind)).toEqual(["line"]);
});

test("files past the line budget show no rows", () => {
  const files = prepareReviewFiles(
    [
      { patch: modified, path: "a.ts" },
      { patch: modified, path: "b.ts" },
    ],
    5,
  );
  expect(files[0]?.overBudget).toBe(false);
  expect(files[1]).toEqual({ overBudget: true, rows: [] });
});

test("word changes need shared context and escape the line's HTML", () => {
  expect(wordChange("abc", "xyz")).toBeUndefined();
  expect(wordChange("a <b> c", "a <i> c")?.new).toEqual(["a <", "i", "> c"]);
  const [file] = prepareReviewFiles([{ patch: "@@ -1,1 +1,1 @@\n-<b>\n+<i>\n", path: "a" }]);
  expect(file?.rows.map((row) => (row.kind === "line" ? row.html : ""))).toEqual([
    "&lt;<mark>b</mark>&gt;",
    "&lt;<mark>i</mark>&gt;",
  ]);
});
