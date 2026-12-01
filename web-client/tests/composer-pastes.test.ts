import { afterEach, expect, test } from "bun:test";
import {
  draftContent,
  draftPrompt,
  isChipPaste,
  pasteToken,
  retainedPastes,
} from "../src/workspace/composer-pastes";
import { parseInlinePastedText } from "../src/workspace/inline-pasted-text";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const log = `${"line of a log\n".repeat(120)}`;

test("pastes of 1,500 trimmed characters become chips", () => {
  expect(isChipPaste(`  ${"x".repeat(1499)}\n\n`)).toBe(false);
  expect(isChipPaste("x".repeat(1500))).toBe(true);
  expect(isChipPaste("👩‍👩‍👧".repeat(1499))).toBe(false);
});

test("chip drafts send the shared pasted-text envelope and decode back to the same runs", () => {
  const paste = { id: "0F8FAD5B-D9CB-469F-A165-70867728950E".toLowerCase(), token: 1, text: log };
  const text = `See ${pasteToken(paste)} please`;
  const prompt = draftPrompt(text, [paste]);
  expect(prompt).toContain('<remotecoder_pasted_text_v2 id="0F8FAD5B-D9CB-469F-A165-70867728950E"');
  expect(parseInlinePastedText(prompt)?.runs).toEqual([
    { type: "text", text: "See " },
    { type: "paste", entry: { id: "0F8FAD5B-D9CB-469F-A165-70867728950E", text: log } },
    { type: "text", text: " please" },
  ]);
  expect(draftPrompt("No chips", [])).toBe("No chips");
  expect(retainedPastes("See please", [paste])).toEqual([]);
});

test("recalled runs become fresh chips with tokens", () => {
  const content = draftContent([
    { type: "text", text: "Before " },
    { type: "paste", entry: { id: "a", text: log } },
  ]);
  expect(content.text).toBe("Before [Pasted text #1]");
  expect(content.pastes).toMatchObject([{ token: 1, text: log }]);
});

test("a chip draft dispatches its envelope through turn/start", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const paste = { id: crypto.randomUUID(), token: 1, text: log };
  workspace.updateDraft({ text: `Look ${pasteToken(paste)}`, pastes: [paste] });
  await workspace.send();
  const input = harness.calls.find((call) => call.method === "turn/start")?.params.input as {
    text: string;
  }[];
  expect(parseInlinePastedText(input[0]?.text ?? "")?.runs.at(-1)).toMatchObject({
    type: "paste",
    entry: { text: log },
  });
  expect(workspace.draft.pastes).toEqual([]);
});
