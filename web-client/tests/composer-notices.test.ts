import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("a gateway warning shows for its host until dismissed", async () => {
  const { workspace, harness } = await setup();
  harness.emit("gateway/warning", {
    kind: "historyIdentityPersistence",
    threadId: null,
    message: "History identities couldn't be saved.",
  });
  expect(workspace.gatewayWarning).toBe("History identities couldn't be saved.");
  workspace.dismissGatewayWarning();
  expect(workspace.gatewayWarning).toBeUndefined();
});

test("a failed settings update stays with its conversation and Retry reapplies it", async () => {
  const { workspace, harness } = await setup();
  let fail = true;
  harness.handler = (method) => {
    if (method === "conversation/settings/update") {
      if (fail) throw new Error("Gateway busy");
      return { status: "nextTurn" };
    }
  };
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  await workspace.chooseReasoning("");
  expect(workspace.settingsFeedback).toMatchObject({
    kind: "failure",
    message: "Could not apply test-model settings: Gateway busy",
  });
  expect(workspace.draft.effort).toBe("high");
  expect(workspace.getSnapshot().error).toBeUndefined();
  fail = false;
  await workspace.retrySettings();
  expect(workspace.draft.effort).toBe("");
  expect(workspace.settingsFeedback).toBeUndefined();
});

test("a draft the browser can't save offers Retry saving draft", async () => {
  const storage = new MemoryStorage();
  const { workspace } = await setup(["mini"], storage);
  const setItem = storage.setItem.bind(storage);
  storage.setItem = () => {
    throw new DOMException("Quota exceeded", "QuotaExceededError");
  };
  workspace.updateDraft({ text: "Unsaved" });
  workspace.flushDrafts();
  expect(workspace.draftSaveError).toBe(
    "The browser could not save your draft. Keep this tab open until it is sent.",
  );
  storage.setItem = setItem;
  workspace.retryDraftSave();
  expect(workspace.draftSaveError).toBeUndefined();
});
