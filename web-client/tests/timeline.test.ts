import { expect, test } from "bun:test";
import { entry, type Item, item } from "../src/protocol/boundary";
import { editHeading, unresolvedEdits } from "../src/ui/chat/transcript/timeline";
import {
  photoGroupAnchor,
  segmentAnchor,
  timelineSegments,
} from "../src/ui/chat/transcript/timeline-segments";
import type { Row } from "../src/workspace/conversation-session";
import { createReplyProjection } from "../src/workspace/reply-edits";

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

test("a pending steer stays at its live turn's tail past later commentary", () => {
  const rows = [
    row("t1", "userMessage", "prompt"),
    row("t1", "commandExecution", "tool1"),
    row("t1", "userMessage", "steer", true),
    row("t1", "agentMessage", "commentary"),
    row("t1", "commandExecution", "tool2"),
  ];
  expect(shape(rows, true)).toEqual(["prompt", "[tool1]", "commentary", "[tool2 live]", "steer"]);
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
  ]);
  expect(photos(rows)).toEqual([
    ["a:0=/same.png", "b:0=/same.png"],
    ["c:0=/c.png", "tool:0=/one.png"],
    ["tool:2=/one.png"],
    ["d:0=/d.png"],
  ]);
});

test("a tool led by a document flushes the earlier run before its event", () => {
  const rows = [
    row("t1", "userMessage", "prompt"),
    viewed("t1", "a"),
    tool("t1", "doc", [{ path: "/report.pdf", mimeType: "application/pdf" }, png("/after.png")]),
  ];
  expect(shape(rows, false)).toEqual([
    "prompt",
    "photos:t1:prompt",
    "[doc]",
    "file:doc:0",
    "photos:t1:doc:0",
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

test("an unconfirmed steer closes its own turn, before the next turn", () => {
  const rows = [
    row("t1", "userMessage", "prompt"),
    row("t1", "commandExecution", "tool1"),
    row("t1", "userMessage", "steer", true),
    row("t1", "agentMessage", "answer"),
    row("t2", "userMessage", "next"),
    row("t2", "commandExecution", "tool2"),
  ];
  expect(shape(rows, false)).toEqual(["prompt", "[tool1]", "answer reply", "steer", "next", "[tool2]"]);
});

test("an earlier concurrent tool completing preserves the photo strip anchor", () => {
  const prompt = row("t1", "userMessage", "prompt");
  const second = tool("t1", "second", [png("/b.png")]);
  const pending = [prompt, tool("t1", "first"), second];
  const finished = [prompt, tool("t1", "first", [png("/a.png")]), second];
  const anchor = (rows: Row[]) => shape(rows, true).find((key) => key.startsWith("photos:"));
  expect(anchor(pending)).toBe("photos:t1:prompt");
  expect(anchor(finished)).toBe(anchor(pending));
});

test("shell summaries apply once per turn across page edges and keep the original command", () => {
  const command = row("r", "commandExecution", "one");
  const answer = row("r", "agentMessage", "answer");
  const rcShellEdits = {
    changes: [{ path: "/b", kind: { type: "add" }, diff: "two\n", rcOrigin: "observed" }],
    incomplete: true,
  };
  command.entry = entry({
    turnId: "r",
    rcShellEdits,
    item: {
      id: "one",
      type: "commandExecution",
      command: "run",
      cwd: "/repo",
      status: "completed",
      rcBashEdits: {
        changes: [{ path: "/a", kind: { type: "add" }, diff: "one\n", rcOrigin: "bash" }],
        incomplete: false,
      },
    },
  });
  answer.entry = entry({ ...answer.entry, rcShellEdits });
  const projected = createReplyProjection()({
    rows: [command, answer],
    turns: new Map([["r", { status: "completed", observedLive: true }]]),
    older: null,
    newer: null,
    historyReloadRequired: false,
    activeTurnId: null,
  }).get("r");
  expect(projected?.paths).toEqual(["/a", "/b"]);
  expect(projected?.commands).toBe(1);
  expect(projected?.observedCount).toBe(1);
  expect(projected?.files[1]?.count).toBe(1);
  expect(projected?.totals.lines).toBeUndefined();
});

test("only terminal edits appear, retaining the latest repeated change and omitting false totals", () => {
  const rows = ["first", "second", "failed"].map((id, i) => {
    const r = row("reply", "fileChange", id);
    r.entry.item = item({
      type: "fileChange",
      id,
      status: i === 2 ? "failed" : "completed",
      changes: [
        { path: "/a", kind: { type: "update" }, diff: i ? "@@ -1 +1 @@\n-3\n+5\n" : "@@ -1 +1 @@\n-1\n+3\n" },
      ],
    });
    return r;
  });
  const conversation = {
    rows,
    turns: new Map([["reply", { status: "completed" as const, observedLive: true }]]),
    older: null,
    newer: null,
    historyReloadRequired: false,
  };
  const replyEdits = createReplyProjection();
  expect(replyEdits({ ...conversation, activeTurnId: "reply" }).size).toBe(0);
  const summary = replyEdits({ ...conversation, activeTurnId: null }).get("reply");
  expect(replyEdits({ ...conversation, activeTurnId: null }).get("reply")).toBe(summary);
  rows.pop();
  expect(replyEdits({ ...conversation, activeTurnId: null }).get("reply")).not.toBe(summary);
  expect(summary?.totals).toEqual({ files: 1, lines: undefined });
  expect(summary?.files[0]?.count).toBe(2);
  expect(summary?.files[0]?.lines.map((line) => line.text)).toEqual(["3", "5"]);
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
