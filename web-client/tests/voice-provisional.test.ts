import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, header, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("a voice thread that never connected is discarded back to a new chat with the same settings", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) => (method === "thread/start" ? { thread: header("voice-created") } : undefined);
  workspace.newConversation();
  workspace.updateDraft({ model: "test-model", cwd: "/workspace/app" });
  const conversation = await workspace.prepareVoiceConversation();
  expect(workspace.selectedHost?.threads.some((thread) => thread.id === "voice-created")).toBe(true);
  workspace.discardProvisionalVoiceConversation(conversation.address);
  expect(workspace.selectedConversation).toBeUndefined();
  expect(workspace.selectedHost?.threads.some((thread) => thread.id === "voice-created")).toBe(false);
  expect(workspace.draft).toMatchObject({ model: "test-model", cwd: "/workspace" });
});

test("a voice thread with messages is never discarded", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) =>
    method === "thread/items/list"
      ? {
          data: [{ turnId: "t", isComplete: true, item: { type: "agentMessage", id: "a", text: "Hi" } }],
          nextCursor: null,
        }
      : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.discardProvisionalVoiceConversation({ hostId: "mini", threadId: "shared" });
  expect(workspace.selectedConversation?.address.threadId).toBe("shared");
});
