import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("preparing to reload requires saved drafts and preserves memory after a storage failure", async () => {
  class Storage extends MemoryStorage {
    unavailable = true;
    override setItem(key: string, value: string) {
      if (this.unavailable && key === "remotecoder.web.drafts.v1") throw new Error("Quota exceeded");
      super.setItem(key, value);
    }
  }
  const storage = new Storage();
  const { workspace } = await setup(["mini"], storage);
  workspace.updateDraft({ text: "Keep this unsent message" });
  expect(() => workspace.prepareForReload()).toThrow("Keep this tab open");
  expect(workspace.draft.text).toBe("Keep this unsent message");
  expect(storage.getItem("remotecoder.web.drafts.v1")).toBeNull();
  workspace.flushDrafts();
  expect(workspace.draftSaveError).toBe(
    "The browser could not save your draft. Keep this tab open until it is sent.",
  );
  storage.unavailable = false;
  workspace.retryDraftSave();
  expect(workspace.draftSaveError).toBeUndefined();
  expect(storage.getItem("remotecoder.web.drafts.v1")).toContain("Keep this unsent message");
  workspace.updateDraft({ text: "Edited after the failure" });
  workspace.prepareForReload();
  expect(storage.getItem("remotecoder.web.drafts.v1")).toContain("Edited after the failure");
});
