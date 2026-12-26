import { afterEach, expect, test } from "bun:test";
import { settledTurn, turnOutcomes } from "../src/ui/chat/transcript/turn-outcomes";
import { cleanupWorkspaces, deferred, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const user = (turnId: string, id: string) => ({
  turnId,
  isComplete: true,
  item: { type: "userMessage", id, content: [{ type: "text", text: id, text_elements: [] }] },
});
const agent = (turnId: string, id: string) => ({
  turnId,
  isComplete: true,
  item: { type: "agentMessage", id, text: id },
});
const outcomes = (workspace: Awaited<ReturnType<typeof setup>>["workspace"]): Record<string, unknown> => {
  const conversation = workspace.selectedConversation;
  return conversation ? Object.fromEntries(turnOutcomes(conversation)) : {};
};

test("history reports failed turns while reply-less history and interruptions stay quiet", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) =>
    method === "thread/items/list"
      ? {
          data: [
            user("stopped", "u4"),
            user("quiet", "u3"),
            agent("bad", "a2"),
            user("bad", "u2"),
            agent("ok", "a1"),
            user("ok", "u1"),
          ],
          nextCursor: null,
        }
      : method === "thread/turns/list"
        ? {
            data: [
              { id: "stopped", status: "interrupted", items: [] },
              { id: "quiet", status: "completed", items: [] },
              { id: "bad", status: "failed", error: { message: "Context window exceeded" }, items: [] },
              { id: "ok", status: "completed", items: [] },
            ],
            nextCursor: null,
          }
        : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  expect(outcomes(workspace)).toEqual({ bad: { kind: "failed", text: "Context window exceeded" } });
});

test("live completions report failures and missing replies, and survive a reload", async () => {
  const { workspace, harness } = await setup();
  const items: (ReturnType<typeof user> | ReturnType<typeof agent>)[] = [];
  harness.handler = (method) =>
    method === "thread/items/list" ? { data: [...items].reverse(), nextCursor: null } : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.emit("turn/started", { threadId: "shared", turn: { id: "quiet" } });
  items.push(user("quiet", "u1"));
  harness.emit("item/completed", { threadId: "shared", ...items.at(0) });
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "quiet", status: "completed" } });
  harness.emit("turn/started", { threadId: "shared", turn: { id: "broke" } });
  items.push(user("broke", "u2"), agent("broke", "a2"));
  harness.emit("item/completed", { threadId: "shared", ...items.at(1) });
  harness.emit("item/completed", { threadId: "shared", ...items.at(2) });
  harness.emit("turn/completed", {
    threadId: "shared",
    turn: { id: "broke", status: "failed", error: null },
  });
  const expected = {
    quiet: { kind: "noReply", text: "The agent finished without a reply." },
    broke: { kind: "failed", text: "The agent stopped with an error." },
  };
  expect(outcomes(workspace)).toEqual(expected);
  expect(workspace.selectedConversation?.error).toBeUndefined();
  await workspace.loadConversation({ hostId: "mini", threadId: "shared" });
  expect(outcomes(workspace)).toEqual(expected);
});

test("a superseded metadata read cannot report an outcome", async () => {
  const { workspace, harness } = await setup();
  const late = deferred<unknown>();
  const requested = deferred<void>();
  let reads = 0;
  harness.handler = (method) => {
    if (method === "thread/items/list") return { data: [user("t", "u1")], nextCursor: null };
    if (method !== "thread/turns/list" || ++reads > 1) return undefined;
    requested.resolve();
    return late.promise;
  };
  const first = workspace.selectConversation({ hostId: "mini", threadId: "shared" }).catch(() => undefined);
  await requested.promise;
  await Bun.sleep(0);
  await workspace.loadConversation({ hostId: "mini", threadId: "shared" });
  late.resolve({
    data: [{ id: "t", status: "failed", error: { message: "stale" }, items: [] }],
    nextCursor: null,
  });
  await first;
  expect(workspace.selectedConversation?.turns.size).toBe(0);
  expect(outcomes(workspace)).toEqual({});
});

test("a reply above the loaded page is not reported missing", async () => {
  const { workspace, harness } = await setup();
  let older: string | null = null;
  harness.handler = (method) =>
    method === "thread/items/list"
      ? {
          data: [
            {
              turnId: "long",
              isComplete: true,
              item: { type: "reasoning", id: "r1", summary: ["Checking"], content: [] },
            },
          ],
          nextCursor: older,
        }
      : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "long", status: "completed" } });
  expect(outcomes(workspace)).toEqual({
    long: { kind: "noReply", text: "The agent finished without a reply." },
  });
  older = "before-r1";
  await workspace.loadConversation({ hostId: "mini", threadId: "shared" });
  expect(outcomes(workspace)).toEqual({});
});

test("a completed turn without rows shows nothing below the running turn", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) =>
    method === "thread/items/list" ? { data: [agent("running", "a1")], nextCursor: "before" } : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.emit("turn/started", { threadId: "shared", turn: { id: "silent" } });
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "silent", status: "completed" } });
  expect(workspace.selectedConversation?.rows.map((row) => row.entry.turnId)).toEqual(["running"]);
  expect(outcomes(workspace)).toEqual({});
});

test("a turn is settled by its recorded end, not by the live connection", () => {
  const ended = {
    rows: [{ entry: { turnId: "ended" } }],
    turns: new Map([["ended", { status: "completed", observedLive: false }]]),
    newer: null,
  } as unknown as Parameters<typeof settledTurn>[0];
  expect(settledTurn(ended, "ended")).toBeDefined();
  expect(settledTurn(ended, "unread")).toBeUndefined();
  expect(settledTurn({ ...ended, activeTurnId: "ended" }, "ended")).toBeUndefined();
  expect(settledTurn({ ...ended, newer: "page" }, "ended")).toBeUndefined();
});
