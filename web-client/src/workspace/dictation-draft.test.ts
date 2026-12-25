import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, MemoryStorage, setup } from "../../tests/fixtures/workspace";
import { ComposerDraftStore } from "./composer-draft-store";
import { draftRecordingSpans, removeDraftRecording } from "./dictation-editor";
import { buildDictatedInput } from "./submission-input";

afterEach(cleanupWorkspaces);

test("a failed required flush restores the draft so retry inserts dictated text once", async () => {
  class FailOnceStorage extends MemoryStorage {
    failures = 0;
    override setItem(key: string, value: string) {
      if (this.failures > 0 && key === "remotecoder.web.drafts.v1") {
        this.failures -= 1;
        throw new Error("Quota exceeded");
      }
      super.setItem(key, value);
    }
  }
  const storage = new FailOnceStorage();
  const { workspace } = await setup(["mini"], storage);
  const key = workspace.draftKey;
  workspace.updateDraft({ text: "Existing words" }, key);
  storage.failures = 2;
  expect(() => workspace.applyDictation(key, "dictated words")).toThrow("could not save your draft");
  expect(() => workspace.applyDictation(key, "dictated words")).toThrow("could not save your draft");
  expect(workspace.getSnapshot().drafts.get(key)?.text).toBe("Existing words");
  workspace.flushDrafts();
  expect(storage.getItem("remotecoder.web.drafts.v1")).toContain("Existing words");
  expect(storage.getItem("remotecoder.web.drafts.v1")).not.toContain("dictated words");
  workspace.applyDictation(key, "dictated words");
  expect(workspace.getSnapshot().drafts.get(key)?.text).toBe("Existing words\ndictated words");
  expect(storage.getItem("remotecoder.web.drafts.v1")).toContain("Existing words\\ndictated words");
});

test.each([
  { limit: "per-draft", drafts: 1, length: 256_000, dictated: 1 },
  { limit: "total", drafts: 5, length: 209_400, dictated: 2_000 },
])(
  "the $limit limit refuses dictation without replacing durable drafts",
  ({ drafts: count, length, dictated }) => {
    const storage = new MemoryStorage();
    const keys = Array.from({ length: count }, (_, index) => `draft-${index}`);
    const createStore = () =>
      new ComposerDraftStore(
        storage,
        () => ({ key: "draft-0", host: undefined }),
        () => new Set(),
        () => undefined,
      );
    const drafts = createStore();
    for (const key of keys) drafts.update({ text: "a".repeat(length) }, key);
    drafts.flushRequired();
    const saved = storage.getItem("remotecoder.web.drafts.v1");
    expect(() => drafts.applyDictation("draft-0", "b".repeat(dictated))).toThrow("storage limits");
    expect(drafts.get("draft-0")?.text).toBe("a".repeat(length));
    expect(storage.getItem("remotecoder.web.drafts.v1")).toBe(saved);
    const restored = createStore();
    restored.restore();
    expect(restored.snapshot.size).toBe(count);
    for (const key of keys) expect(restored.get(key)?.text).toBe("a".repeat(length));
    restored.update({ text: "under the limit" });
    restored.flushRequired();
    const after = createStore();
    after.restore();
    expect(after.get("draft-0")?.text).toBe("under the limit");
  },
);

test("editing before and after a draft recording preserves its wire position beside pasted text", async () => {
  const { workspace } = await setup(["mini"], new MemoryStorage());
  const paste = { id: "paste", token: 1, text: "Pasted reference" };
  const reference = {
    hostId: "mini",
    uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
    sha256: "3".repeat(64),
  };
  workspace.updateDraft({ text: "Before [Pasted text #1]", pastes: [paste] });
  workspace.applyDictation(workspace.draftKey, "Recorded words", undefined, reference);
  const initial = workspace.draft;
  const first = draftRecordingSpans(initial)[0];
  if (!first) throw new Error("Expected an atomic recording");
  workspace.updateDraft(
    { text: `${initial.text.slice(0, first.textSpan.end)}…${initial.text.slice(first.textSpan.end)}` },
    workspace.draftKey,
    {
      start: first.textSpan.end,
      end: first.textSpan.end,
    },
  );
  const edited = workspace.draft;
  const second = draftRecordingSpans(edited)[0];
  if (!second) throw new Error("The edit removed the recording");
  expect(edited.text.slice(second.recordingSpan.start, second.recordingSpan.end)).toBe("Recorded words");
  workspace.updateDraft({ text: `${edited.text}!` }, workspace.draftKey, {
    start: edited.text.length,
    end: edited.text.length,
  });
  const { input } = buildDictatedInput(workspace.draft, "", "direct", () => undefined);
  expect(input.map((part) => part.type)).toEqual(["text", "rcDictation", "text"]);
  expect(input[1]).toEqual({
    type: "rcDictation",
    text: "Recorded words",
    uploadId: reference.uploadId,
    sha256: reference.sha256,
  });
  const finalDraft = workspace.draft;
  const recording = draftRecordingSpans(finalDraft)[0];
  if (!recording) throw new Error("The edit removed the recording");
  workspace.updateDraft(removeDraftRecording(finalDraft, recording.clip, recording.recordingSpan, true));
  expect(workspace.draft.text).toEndWith("…Recorded words!");
  expect(workspace.draft.dictationClips).toEqual([]);
  expect(workspace.draft.pastes).toEqual([paste]);
});
