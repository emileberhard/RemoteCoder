import { afterEach, expect, test } from "bun:test";
import type { QueuedSubmission } from "../src/protocol/generated/v2/QueuedSubmission";
import { restorableComposerRuns } from "../src/workspace/sent-prompt-recall";
import { activity, cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const queued = (id: string, text: string): QueuedSubmission => ({
  id,
  clientUserMessageId: `client-${id}`,
  input: [{ type: "text", text, text_elements: [] }],
});

async function withQueue(entries: QueuedSubmission[], running = false) {
  const result = await setup();
  let queue = entries;
  let deleted = true;
  result.harness.handler = (method, params) => {
    if (method === "daemon/activeTurns")
      return { ...activity(), activeTurns: running ? [{ threadId: "shared", turnId: "active" }] : [] };
    if (method === "thread/queue/list") return { data: queue, nextCursor: null };
    if (method === "thread/queue/delete") {
      queue = queue.filter((entry) => entry.id !== params.queuedSubmissionId);
      return { deleted };
    }
    if (method === "thread/queue/start") {
      queue = queue.filter((entry) => entry.id !== params.queuedSubmissionId);
      return { turn: { id: "queued-turn" } };
    }
    return undefined;
  };
  await result.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  return { ...result, alreadyGone: () => (deleted = false) };
}

test("Send Now starts the exact queued submission and admits its turn", async () => {
  const { workspace, harness } = await withQueue([queued("q1", "First"), queued("q2", "Second")]);
  await workspace.startQueued("q2");
  expect(harness.calls.find((call) => call.method === "thread/queue/start")?.params).toEqual({
    threadId: "shared",
    queuedSubmissionId: "q2",
  });
  expect(workspace.selectedConversation?.activeTurnId).toBe("queued-turn");
  expect(workspace.selectedConversation?.queue).toMatchObject({
    status: "ready",
    value: { entries: [{ id: "q1" }] },
  });
});

test("Send Now refuses while a turn runs", async () => {
  const { workspace, harness } = await withQueue([queued("q1", "First")], true);
  await expect(workspace.startQueued("q1")).rejects.toThrow("Wait for the running turn");
  expect(harness.calls.map((call) => call.method)).not.toContain("thread/queue/start");
});

test("Edit removes the queued message and appends its text to the draft", async () => {
  const { workspace } = await withQueue([queued("q1", "Queued follow-up")]);
  workspace.updateDraft({ text: "Already typed" });
  await workspace.editQueued(queued("q1", "Queued follow-up"));
  expect(workspace.draft.text).toBe("Already typed\nQueued follow-up");
  expect(workspace.selectedConversation?.queue).toMatchObject({ value: { entries: [] } });
});

test("Edit keeps the draft unchanged when the gateway had already started or removed the entry", async () => {
  const { workspace, alreadyGone } = await withQueue([queued("q1", "Queued follow-up")]);
  alreadyGone();
  workspace.updateDraft({ text: "Typed" });
  await workspace.editQueued(queued("q1", "Queued follow-up"));
  expect(workspace.draft.text).toBe("Typed");
});

test("queued messages with uploaded files are not restorable into the composer", () => {
  expect(
    restorableComposerRuns(
      queued(
        "q1",
        "Look\n\nAttached files (uploaded to this host; use these absolute paths):\n- /tmp/uploads/a.png",
      ).input,
    ),
  ).toBeUndefined();
  expect(restorableComposerRuns(queued("q2", "Plain").input)).toEqual({
    runs: [{ type: "text", text: "Plain" }],
    visualPins: [],
  });
});
