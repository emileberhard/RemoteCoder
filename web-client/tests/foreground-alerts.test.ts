import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
const reply = (text: string) => ({
  data: [{ turnId: "t", isComplete: true, item: { type: "agentMessage", id: "a", text } }],
  nextCursor: null,
});

test("another conversation's completion banners once with its last reply and opens the exact thread", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "open" });
  harness.handler = (method, params) =>
    method === "thread/items/list" && params.threadId === "other" ? reply("All  tests\npass.") : undefined;
  harness.emit("turn/completed", { threadId: "open", turn: { id: "t1", status: "completed" } });
  await settle();
  expect(workspace.getSnapshot().alert).toBeUndefined();
  harness.emit("turn/completed", { threadId: "other", turn: { id: "t2", status: "completed" } });
  await settle();
  const alert = workspace.getSnapshot().alert;
  expect(alert).toMatchObject({
    outcome: "success",
    title: "Codex finished",
    body: "All tests pass.",
    address: { hostId: "mini", threadId: "other" },
  });
  workspace.dismissAlert(alert?.id ?? "");
  harness.emit("turn/completed", { threadId: "other", turn: { id: "t2", status: "completed" } });
  await settle();
  expect(workspace.getSnapshot().alert).toBeUndefined();
  harness.emit("turn/completed", { threadId: "other", turn: { id: "t3", status: "failed" } });
  await settle();
  const failure = workspace.getSnapshot().alert;
  expect(failure).toMatchObject({ outcome: "failure", title: "Codex ended" });
  await workspace.openAlert(failure?.id ?? "");
  expect(workspace.getSnapshot().selected).toMatchObject({ hostId: "mini", threadId: "other" });
  expect(workspace.getSnapshot().alert).toBeUndefined();
});

test("a failed preview read keeps the native fallback body and muted threads stay silent", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) =>
    method === "thread/items/list" ? Promise.reject(new Error("busy")) : undefined;
  harness.emit("turn/completed", { threadId: "other", turn: { id: "t1", status: "interrupted" } });
  await settle();
  expect(workspace.getSnapshot().alert).toMatchObject({ body: "Turn ended: interrupted" });
  harness.marks = {
    ...harness.marks,
    revision: 1,
    threads: { quiet: { revision: 1, markedUnread: false, muted: true } },
  };
  await workspace.refreshHost("mini");
  harness.emit("turn/completed", { threadId: "quiet", turn: { id: "t2", status: "completed" } });
  await settle();
  expect(workspace.getSnapshot().alert?.address.threadId).toBe("other");
});

test("a newly asked pending question banners and opening the conversation clears it", async () => {
  const { workspace, harness } = await setup();
  const askedAtMs = Date.now() + 1000;
  harness.handler = (method) =>
    method === "conversation/questions/read"
      ? {
          threads: [
            {
              threadId: "asker",
              epoch: "e",
              revision: 1,
              coverage: "ready",
              records: [
                {
                  itemId: "q1",
                  turnId: "t",
                  revision: 1,
                  askedAtMs,
                  questions: [
                    { index: 0, title: "Which branch?", options: [], resolution: "pending", answer: null },
                  ],
                },
              ],
              pendingItemIds: ["q1"],
            },
          ],
        }
      : undefined;
  harness.emit("conversation/questions/changed", { threadId: "asker" });
  await settle();
  await settle();
  expect(workspace.getSnapshot().alert).toMatchObject({
    outcome: "question",
    title: "Codex has a question",
    body: "Which branch?",
  });
  await workspace.selectConversation({ hostId: "mini", threadId: "asker" });
  expect(workspace.getSnapshot().alert).toBeUndefined();
});
