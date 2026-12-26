import { expect, test } from "bun:test";
import { type Item, item } from "../src/protocol/boundary";
import { editHeading, unresolvedEdits } from "../src/ui/chat/transcript/timeline";
import {
  photoGroupAnchor,
  segmentAnchor,
  timelineSegments,
} from "../src/ui/chat/transcript/timeline-segments";
import type { Row } from "../src/workspace/conversation-session";

const row = (turnId: string, type: string, id: string, steer = false): Row => ({
  steer,
  bytes: 0,
  revision: 0,
  ...(steer ? { delivery: "admitted" as const } : {}),
  entry: {
    turnId,
    item: { type, id, text: id, content: [] } as unknown as Item,
    startedAtMs: 0,
    completedAtMs: 0,
    isComplete: true,
  },
});
const shape = (rows: Row[], active: boolean) =>
  timelineSegments(rows, active).map((segment) =>
    segment.kind === "row"
      ? `${segment.row.entry.item.id}${segment.reply ? " reply" : ""}`
      : segment.kind === "photos"
        ? `photos:${segment.group.id}`
        : segment.kind === "file"
          ? `file:${segment.id}`
          : `[${segment.rows.map((entry) => entry.entry.item.id).join(",")}${segment.live ? " live" : ""}]`,
  );

for (const [name, active, tail, expected] of [
  [
    "a pending steer stays at its live turn's tail past later commentary",
    true,
    [row("t1", "commandExecution", "tool2")],
    ["prompt", "[tool1]", "commentary", "[tool2 live]", "steer"],
  ],
  [
    "an unconfirmed steer closes its own turn, before the next turn",
    false,
    [row("t2", "userMessage", "next"), row("t2", "commandExecution", "tool2")],
    ["prompt", "[tool1]", "commentary reply", "steer", "next", "[tool2]"],
  ],
] as const)
  test(name, () => {
    const rows = [
      row("t1", "userMessage", "prompt"),
      row("t1", "commandExecution", "tool1"),
      row("t1", "userMessage", "steer", true),
      row("t1", "agentMessage", "commentary"),
      ...tail,
    ];
    expect(shape(rows, active)).toEqual([...expected]);
  });

test("a message before a steer in its own turn is not the turn's reply", () => {
  const rows = [
    row("t1", "userMessage", "prompt"),
    row("t1", "agentMessage", "before"),
    row("t1", "userMessage", "steer"),
    row("t1", "agentMessage", "after"),
    row("t2", "userMessage", "next"),
    row("t2", "agentMessage", "last"),
  ];
  expect(shape(rows, false)).toEqual(["prompt", "before", "steer", "after reply", "next", "last reply"]);
});

const viewed = (turnId: string, id: string, path = `/${id}.png`, rcMedia?: unknown[]) => {
  const value = row(turnId, "imageView", id);
  value.entry.item = item({ type: "imageView", id, path, ...(rcMedia ? { rcMedia } : {}) });
  return value;
};
const tool = (
  turnId: string,
  id: string,
  media?: { path: string; mimeType: string; name?: string }[],
  extra = {},
) => {
  const value = row(turnId, "mcpToolCall", id);
  value.entry.item = item({
    type: "mcpToolCall",
    id,
    server: "computer",
    tool: "screenshot",
    status: media ? "completed" : "inProgress",
    ...(media ? { rcMedia: media } : {}),
    ...extra,
  });
  return value;
};
const png = (path: string, name?: string) => ({ path, mimeType: "image/png", ...(name ? { name } : {}) });
const photos = (rows: Row[], active = false) =>
  timelineSegments(rows, active).flatMap((segment) =>
    segment.kind === "photos" ? [segment.group.photos.map((photo) => `${photo.id}=${photo.media.path}`)] : [],
  );

test("image views and tool media join one group after their tool events", () => {
  const rows = [
    row("t1", "commandExecution", "before"),
    viewed("t1", "view", "/original.png", [png("/retained.png")]),
    tool("t1", "mcp", [png("/retained/mcp.png", "Screen"), png("/retained/mcp-2.png")]),
    tool("t1", "dynamic", [png("/retained/dynamic.png")], { type: "dynamicToolCall" }),
    row("t1", "agentMessage", "answer"),
  ];
  expect(shape(rows, false)).toEqual(["[before,mcp,dynamic]", "photos:t1:start", "answer reply"]);
  expect(photos(rows)).toEqual([
    [
      "view:0=/retained.png",
      "mcp:0=/retained/mcp.png",
      "mcp:1=/retained/mcp-2.png",
      "dynamic:0=/retained/dynamic.png",
    ],
  ]);
  const group = timelineSegments(rows, false).find((segment) => segment.kind === "photos");
  expect(group?.kind === "photos" && group.group.photos.map((photo) => photo.media.name)).toEqual([
    "original.png",
    "Screen",
    "screenshot",
    "screenshot",
  ]);
  expect(timelineSegments([viewed("t1", "plain", "/dir/original.png")], false)[0]).toMatchObject({
    kind: "photos",
    group: { photos: [{ media: { path: "/dir/original.png", mimeType: "image/*", name: "original.png" } }] },
  });
});

test("activity, documents and turn edges split runs while repeated paths stay distinct", () => {
  const rows = [
    row("t1", "userMessage", "prompt"),
    viewed("t1", "a", "/same.png"),
    viewed("t1", "b", "/same.png"),
    row("t1", "commandExecution", "cmd"),
    viewed("t1", "c"),
    tool("t1", "tool", [
      png("/one.png"),
      { path: "/report.pdf", mimeType: "application/pdf" },
      png("/one.png"),
    ]),
    row("t2", "userMessage", "next"),
    viewed("t2", "d"),
    tool("t2", "doc", [{ path: "/lead.pdf", mimeType: "application/pdf" }, png("/after.png")]),
  ];
  expect(shape(rows, false)).toEqual([
    "prompt",
    "photos:t1:prompt",
    "[cmd,tool]",
    "photos:t1:b:0",
    "file:tool:1",
    "photos:t1:tool:1",
    "next",
    "photos:t2:next",
    "[doc]",
    "file:doc:0",
    "photos:t2:doc:0",
  ]);
  expect(photos(rows)).toEqual([
    ["a:0=/same.png", "b:0=/same.png"],
    ["c:0=/c.png", "tool:0=/one.png"],
    ["tool:2=/one.png"],
    ["d:0=/d.png"],
    ["doc:1=/after.png"],
  ]);
});

test("visual placements and compaction flush runs; steers, silent reasoning and blank replies do not", () => {
  const visual = tool("t1", "visual", undefined, {
    status: "completed",
    rcVisual: { digest: "a".repeat(64), title: "Chart" },
  });
  const silent = row("t1", "reasoning", "silent");
  silent.entry.item = item({ type: "reasoning", id: "silent", summary: [], content: [] });
  const blank = row("t1", "agentMessage", "blank");
  blank.entry.item = item({ type: "agentMessage", id: "blank", text: " \n" });
  const rows = [
    viewed("t1", "a"),
    blank,
    silent,
    row("t1", "userMessage", "steer", true),
    viewed("t1", "b"),
    visual,
    viewed("t1", "c"),
    row("t1", "contextCompaction", "compact"),
    viewed("t1", "d"),
  ];
  expect(shape(rows, false)).toEqual([
    "photos:t1:start",
    "[visual]",
    "visual",
    "photos:t1:visual",
    "compact",
    "photos:t1:compact",
    "steer",
  ]);
  expect(photos(rows)).toEqual([["a:0=/a.png", "b:0=/b.png"], ["c:0=/c.png"], ["d:0=/d.png"]]);
});

test("a live completion extends the same group that reload produces", () => {
  const prompt = row("t1", "userMessage", "prompt");
  const running = [prompt, viewed("t1", "a"), tool("t1", "shot")];
  expect(shape(running, true)).toEqual(["prompt", "photos:t1:prompt", "[shot live]"]);
  const completed = [prompt, viewed("t1", "a"), tool("t1", "shot", [png("/shot.png")])];
  expect(shape(completed, true)).toEqual(["prompt", "[shot]", "photos:t1:prompt", "[ live]"]);
  expect(shape(completed, false)).toEqual(["prompt", "[shot]", "photos:t1:prompt"]);
  expect(photos(completed, true)).toEqual([["a:0=/a.png", "shot:0=/shot.png"]]);
  for (const earlier of [tool("t1", "first"), tool("t1", "first", [png("/a.png")])])
    expect(shape([prompt, earlier, tool("t1", "second", [png("/b.png")])], true)).toContain(
      "photos:t1:prompt",
    );
});

test("search reveals any group member through its group anchor", () => {
  const rows = [
    row("t1", "userMessage", "prompt"),
    viewed("t1", "a"),
    row("t1", "commandExecution", "cmd"),
    viewed("t1", "b"),
    tool("t1", "shot", [png("/shot.png")]),
  ];
  const segments = timelineSegments(rows, false);
  const last = segments.at(-1);
  if (last?.kind !== "photos") throw new Error("Expected a photo group");
  expect(segmentAnchor(segments, "shot")).toBe(photoGroupAnchor(last.group));
  expect(segmentAnchor(segments, "b")).toBe(photoGroupAnchor(last.group));
  expect(segmentAnchor(segments, "cmd")).toBe("cmd");
  expect(segmentAnchor(segments, "prompt")).toBe("prompt");
});

test("failed activity resolves only for a later successful write to the same path and turn", () => {
  const write = (id: string, status: string, paths: string[]) => {
    const r = row("one", "fileChange", id);
    r.entry.item = item({
      type: "fileChange",
      id,
      status,
      changes: paths.map((path) => ({ path, kind: { type: "add" }, diff: "x" })),
    });
    return r;
  };
  const failed = write("first", "failed", ["a"]);
  const done = write("second", "completed", ["b"]);
  const retry = write("retry", "completed", ["a"]);
  expect(editHeading([failed, done], false, unresolvedEdits([failed, done]))).toBe("Couldn’t edit a");
  expect(
    editHeading([failed], false, unresolvedEdits([failed, row("one", "agentMessage", "message"), retry])),
  ).toBeUndefined();
  expect(editHeading([write("same", "inProgress", ["a", "a"])], true, new Map())).toBe("Creating a");
  expect(editHeading([write("empty", "inProgress", [])], true, new Map())).toBe("Editing files");
});
