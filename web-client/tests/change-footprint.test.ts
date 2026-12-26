import { expect, test } from "bun:test";
import fixture from "../../protocol-fixtures/changes/turn-edits.json";
import { type TurnEdits, turnEdits } from "../src/protocol/boundary";
import {
  changeFootprint,
  footprintSummary,
  footprintTitle,
  reviewFootprint,
} from "../src/workspace/change-footprint";
import { decodeEditsReview } from "../src/workspace/conversation-changes";

const footprint = (name: keyof typeof fixture) => changeFootprint(turnEdits(fixture[name]));
const edits = (paths: string[]): TurnEdits => ({
  turnId: "turn",
  revision: 1,
  complete: true,
  checkouts: ["/repo"],
  files: paths.map((path) => ({ path, checkout: 0, kind: "edited", hasPatch: true })),
  unlistedFiles: 0,
});

test("a large turn groups its files by folder, a small one lists them", () => {
  const large = footprint("large");
  expect(large?.areas.map(({ name, files }) => [name, files.length])).toEqual([
    ["Core", 7],
    ["RemoteCoder", 4],
    ["web-client", 4],
    ["host-daemon-rs", 3],
    ["docs", 2],
  ]);
  expect(large?.files).toEqual(large?.areas.flatMap((area) => area.files) ?? []);
  expect(large?.lines).toEqual({ additions: 554, deletions: 81 });
  expect(large?.files[0]?.directoryInArea).toBe("Sources/RemoteCoderCore/Drafts");
  const record = fixture.large;
  const review = decodeEditsReview({
    ...record,
    files: record.files.map((file) => ({ ...file, patch: "", replacedInvalidUtf8: false })),
    capturedAtMs: 0,
  });
  const loaded = reviewFootprint(record.turnId, review);
  expect(loaded?.areas.map(({ files }) => files.map(({ key }) => key))).toEqual(
    large?.areas.map(({ files }) => files.map(({ key }) => key)),
  );
  expect(loaded?.lines).toEqual(large?.lines);
  expect(footprint("twoFiles")).toMatchObject({ areas: [], count: 2, lines: { additions: 5, deletions: 3 } });
  expect(footprint("twoCheckouts")?.files.map((file) => file.directory)).toEqual(["drafts", "configs"]);
});

test("only a counted turn has a total, and nothing known or left shows no card", () => {
  const partial = footprint("incomplete");
  if (!partial) throw new Error("Missing footprint");
  expect(partial.lines).toBeUndefined();
  expect(footprintTitle(partial)).toBe("341+ files");
  expect(footprintSummary(partial)).toBe("At least 341 files");
  expect(footprint("huge")).toMatchObject({ count: 341, lines: { additions: 5102, deletions: 12 } });
  expect(footprint("unknown")).toBeUndefined();
  expect(footprint("undone")).toBeUndefined();
});

test("areas start where the folders differ and the smallest share one", () => {
  const areas = (paths: string[]) => changeFootprint(edits(paths))?.areas.map((area) => area.name);
  expect(areas(["src/app/a/1", "src/app/b/1", "src/app/b/2", "src/app/root"])).toEqual(["b", "a", "app"]);
  expect(areas(["README.md", "a/1", "a/2", "b/1"])).toEqual(["a", "Top level", "b"]);
  const many = Array.from({ length: 9 }, (_, index) => `folder${index}/file`);
  expect(areas([...many, "folder8/other"])).toEqual([
    "folder8",
    "folder0",
    "folder1",
    "folder2",
    "folder3",
    "Other",
  ]);
});
