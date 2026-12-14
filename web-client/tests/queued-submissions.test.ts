import { afterEach, expect, test } from "bun:test";
import type { QueuedSubmission } from "../src/protocol/boundary";
import { restorableComposerRuns } from "../src/workspace/sent-prompt-recall";
import { activity, cleanupWorkspaces, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const queued = (id: string, text: string): QueuedSubmission => ({
  id,
  clientUserMessageId: `client-${id}`,
  input: [{ type: "text", text, text_elements: [] }],
});

async function withQueue(entries: QueuedSubmission[], running = false) {
  const storage = new MemoryStorage();
  const result = await setup(["mini"], storage);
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
  return { ...result, storage, alreadyGone: () => (deleted = false) };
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

test("queue Edit persists an ordered dictation reference before removing the gateway entry", async () => {
  const submission: QueuedSubmission = {
    id: "q1",
    clientUserMessageId: "c1",
    input: [
      { type: "text", text: "👋 ", text_elements: [] },
      {
        type: "rcDictation",
        text: "Keep it",
        uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
        sha256: "2".repeat(64),
      },
      {
        type: "text",
        text: " next\n\nAttached files (uploaded to this host; use these absolute paths):\n- /tmp/uploads/a.png",
        text_elements: [],
      },
    ],
  };
  const { workspace, harness, storage } = await withQueue([submission]);
  const handler = harness.handler;
  harness.handler = (method, params) => {
    if (method === "thread/queue/delete") {
      const saved = storage.getItem("remotecoder.web.drafts.v1");
      expect(saved).toContain(JSON.stringify("Typed\n👋 Keep it next"));
      expect(saved).toContain("dd781352-e9ce-478a-a8bc-4b46393eb41c");
    }
    return handler?.(method, params);
  };
  workspace.updateDraft({ text: "Typed" });
  await workspace.editQueued(submission);
  expect(workspace.draft.text).toBe("Typed\n👋 Keep it next");
  expect(workspace.draft.dictationClips?.[0]).toMatchObject({ location: 9, length: 7, hostId: "mini" });
  expect(workspace.draft.uncertain).toBeUndefined();
  expect(workspace.draft.attachments[0]).toMatchObject({ name: "a.png", path: "/tmp/uploads/a.png" });
});
