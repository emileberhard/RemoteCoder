import { afterEach, expect, test } from "bun:test";
import { Workspace } from "../src/workspace/workspace";
import { cleanupWorkspaces, Harness, header, host, model, setup, workspaces } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("a failed model list says why and Retry reloads the catalog", async () => {
  let harness: Harness | undefined;
  const workspace = new Workspace((_host, event) => {
    harness = new Harness(event);
    harness.handler = (method) => {
      if (method === "model/list") throw new Error("Gateway timed out");
    };
    return harness;
  });
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  await workspace.refreshHost("mini");
  if (!harness) throw new Error("Missing harness");
  expect(workspace.modelUnavailable(undefined)).toEqual({
    reason: "Codex models couldn't load: Gateway timed out",
    retry: "catalog",
  });
  harness.handler = (method) => (method === "model/list" ? { data: [model], nextCursor: null } : undefined);
  await workspace.retryModelSettings();
  const choice = workspace.choices().find((entry) => entry.id === "test-model");
  expect(choice).toBeDefined();
  expect(workspace.modelUnavailable(choice)).toBeUndefined();
});

test("hidden Codex models and an unoffered draft model each name their reason", async () => {
  const { workspace } = await setup();
  workspace.updateDraft({ model: "", provider: "codex" });
  expect(workspace.modelUnavailable(undefined)?.reason).toBe(
    "No Codex models are shown. Choose models in Settings.",
  );
  workspace.updateDraft({ model: "retired-model", provider: "codex" });
  expect(workspace.modelUnavailable(undefined)?.reason).toBe(
    "This host doesn't offer retired-model. Choose another model.",
  );
});

test("a conversation without model settings retries by reading the thread", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) => {
    if (method === "thread/read")
      return { thread: { ...header("fresh"), model: null, reasoningEffort: null } };
  };
  await workspace.selectConversation({ hostId: "mini", threadId: "fresh" });
  workspace.updateDraft({ model: "" });
  expect(workspace.modelUnavailable(undefined)).toEqual({
    reason: "Could not load this conversation’s model settings.",
    retry: "conversation",
  });
  harness.handler = (method) => {
    if (method === "thread/read") return { thread: { ...header("fresh"), model: "test-model" } };
  };
  await workspace.retryModelSettings();
  expect(workspace.draft.model).toBe("test-model");
});

test("retired Claude Gemini history opens but its model cannot submit another turn", async () => {
  const { workspace, harness } = await setup();
  const address = { hostId: "mini", threadId: "claude_gemini" };
  const oldChat = {
    ...header(address.threadId),
    model: "router/google/gemini-3.8-flash",
    modelProvider: "router",
  };
  harness.handler = (method) => {
    if (method === "claude/thread/list") return { data: [oldChat], nextCursor: null };
    if (method === "thread/read") return { thread: oldChat };
    if (method === "thread/items/list")
      return {
        data: [
          {
            turnId: "done",
            isComplete: true,
            startedAtOrdinal: 1,
            item: { type: "agentMessage", id: "old-answer", text: "Readable Gemini answer" },
          },
        ],
        nextCursor: null,
      };
  };
  await workspace.refreshHost("mini");
  expect(workspace.selectedHost?.threads.some((thread) => thread.id === address.threadId)).toBe(true);
  await workspace.selectConversation(address);
  expect(workspace.selectedConversation?.rows.map((row) => row.entry.item.id)).toContain("old-answer");
  const option = workspace.choices().find((choice) => choice.id === oldChat.model);
  const reason = "This host no longer offers this Gemini model in Claude Code.";
  expect(workspace.modelUnavailable(option)?.reason).toBe(reason);
  workspace.updateDraft({ text: "Continue" });
  await expect(workspace.send()).rejects.toThrow("Choose a model");
  await expect(workspace.prepareVoiceConversation()).rejects.toThrow(reason);
  expect(harness.calls.some((call) => call.method === "turn/start")).toBe(false);
});
