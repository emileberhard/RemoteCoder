import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("Restore Everyone puts back the voices filtering removed, after edits before them", async () => {
  const { workspace } = await setup(["mini"], new MemoryStorage());
  workspace.updateDraft({ text: "Intro  " });
  workspace.applyDictation(workspace.draftKey, "mine", "mine and theirs");
  workspace.applyDictation(workspace.draftKey, "second", "  second plus another  ");
  expect(workspace.draft.text).toBe("Intro\nmine\nsecond");
  workspace.updateDraft({ text: `New ${workspace.draft.text}` });
  expect(workspace.draft.dictationRestores).toHaveLength(2);
  workspace.restoreEveryone();
  expect(workspace.draft.text).toBe("New Intro\nmine and theirs\nsecond plus another");
  expect(workspace.draft.dictationRestores).toEqual([]);
});

test("editing inside filtered text drops its restore; an unfiltered result records none", async () => {
  const { workspace } = await setup(["mini"], new MemoryStorage());
  workspace.applyDictation(workspace.draftKey, "mine", "mine and theirs");
  workspace.applyDictation(workspace.draftKey, "same", "same");
  expect(workspace.draft.dictationRestores).toEqual([
    { location: 0, length: 4, everyone: "mine and theirs" },
  ]);
  workspace.updateDraft({ text: "mike\nsame" });
  expect(workspace.draft.dictationRestores).toBeUndefined();
});

test("a dictation whose own voice was filtered out leaves a restore point at the end", async () => {
  const { workspace } = await setup(["mini"], new MemoryStorage());
  workspace.updateDraft({ text: "Intro" });
  workspace.applyDictation(workspace.draftKey, "", "only the others");
  expect(workspace.draft.text).toBe("Intro");
  expect(workspace.draft.dictationRestores).toEqual([
    { location: 5, length: 0, everyone: "only the others" },
  ]);
  workspace.restoreEveryone();
  expect(workspace.draft.text).toBe("Intro\nonly the others");
});
