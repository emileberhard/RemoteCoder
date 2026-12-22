import { expect, test } from "bun:test";
import { item } from "../src/protocol/boundary";
import { editBases } from "../src/ui/chat/transcript/fork-points";
import type { Conversation, Row, TurnStatus } from "../src/workspace/conversation-session";

const user = (id: string, turnId: string, text = id, extra: Record<string, unknown> = {}) =>
  ({
    entry: { turnId, item: { type: "userMessage", id, content: [{ type: "text", text }] } },
    ...extra,
  }) as unknown as Row;
const agent = (id: string, turnId: string) =>
  ({ entry: { turnId, item: { type: "agentMessage", id, text: "ok" } } }) as unknown as Row;
const done: TurnStatus = { status: "completed", observedLive: false };

function conversation(rows: Row[], options: { older?: string; turns?: string[]; provider?: string } = {}) {
  return {
    rows,
    older: options.older ?? null,
    turns: new Map((options.turns ?? ["t1", "t2"]).map((id) => [id, done])),
    header: { provider: options.provider ?? "codex" },
  } as unknown as Conversation;
}

test("the first message edits from the start and a later one forks after the finished turn before it", () => {
  const rows = [user("first", "t1"), agent("a1", "t1"), user("second", "t2"), agent("a2", "t2")];
  const bases = editBases(conversation(rows), false);
  expect([...bases]).toEqual([
    ["first", { turnId: "t1", lastTurnId: null, text: "first" }],
    ["second", { turnId: "t2", lastTurnId: "t1", text: "second" }],
  ]);
  const gemini = conversation(rows, { provider: "antigravity" });
  expect([...editBases(gemini, true)]).toEqual([...bases]);
  expect(editBases(gemini, false).size).toBe(0);
});

test("steers, a partly loaded oldest turn and an unknown previous turn are not editable", () => {
  expect([
    ...editBases(conversation([user("head", "t1"), agent("a", "t1"), user("steer", "t1")]), false).keys(),
  ]).toEqual(["head"]);
  expect([
    ...editBases(
      conversation([user("partial", "t1"), agent("a", "t1"), user("later", "t2")], { older: "cursor" }),
      false,
    ).keys(),
  ]).toEqual(["later"]);
  expect([
    ...editBases(conversation([user("first", "t1"), user("second", "t2")], { turns: [] }), false).keys(),
  ]).toEqual(["first"]);
});

test("unsent, image and file messages are not editable", () => {
  const image = {
    entry: {
      turnId: "t1",
      item: {
        type: "userMessage",
        id: "img",
        content: [
          { type: "text", text: "x" },
          { type: "localImage", path: "/a.png" },
        ],
      },
    },
  } as unknown as Row;
  expect(editBases(conversation([image]), false).size).toBe(0);
  expect(
    editBases(conversation([user("sending", "submission-1", "hi", { delivery: "sending" })]), false).size,
  ).toBe(0);
  expect(
    editBases(
      conversation([
        user(
          "files",
          "t1",
          "Look\n\nAttached files (uploaded to this host; use these absolute paths):\n- /tmp/a.txt",
        ),
      ]),
      false,
    ).size,
  ).toBe(0);
});

test("document presentation preserves editing, only verified agents lose prompt actions", () => {
  const text = "<report>ready</report>";
  const editable = (rcInput: unknown) => {
    const row = user("doc", "t1", text);
    const parsed = item({ ...row.entry.item, rcInput });
    const views = editBases(conversation([{ ...row, entry: { ...row.entry, item: parsed } }]), false);
    return [parsed.type === "userMessage" && parsed.rcInput?.kind, views.get("doc")?.text];
  };
  expect(
    editable({ kind: "xml", root: "report", preview: "ready", fields: [{ label: "Text", text: "ready" }] }),
  ).toEqual(["xml", text]);
  expect(
    editable({
      kind: "automation",
      runs: [{ name: "watch", runId: "id", summary: "Passed", task: "Check", event: "{}" }],
    }),
  ).toEqual(["automation", text]);
  expect(
    editable({
      kind: "agent",
      agent: { kind: "message", body: "ready", sender: { hostId: "host", threadId: "thread" } },
    }),
  ).toEqual(["agent", undefined]);
  expect(editable({ kind: "agent", agent: { kind: "message", body: "ready" } })).toEqual([undefined, text]);
});
