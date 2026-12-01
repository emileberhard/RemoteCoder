import { expect, test } from "bun:test";
import fixtures from "../../protocol-fixtures/attachments/pasted-text-v2-cases.json";
import contextFixtures from "../../protocol-fixtures/attachments/visual-context-v1-cases.json";
import {
  encodeInlinePrompt,
  expandedText,
  type InlineRun,
  inlineSummary,
  parseInlinePastedText,
  pastedEntries,
  pastedTextTitle,
} from "../src/workspace/inline-pasted-text";
import { userMessageCopyText, userMessageText } from "../src/workspace/user-message-text";

type FixtureRun = { text: { _0: string } } | { paste: { _0: { id: string; text: string } } };
const runs = (value: FixtureRun[]): InlineRun[] =>
  value.map((run) =>
    "text" in run ? { type: "text", text: run.text._0 } : { type: "paste", entry: run.paste._0 },
  );
const ids = (entries: { id: string; text: string }[]) =>
  entries.map((entry) => ({ id: entry.id.toUpperCase(), text: entry.text }));

test("native pasted-text fixtures decode, reject malformed markers and round-trip", () => {
  for (const fixture of fixtures) {
    const parsed = parseInlinePastedText(fixture.prompt);
    const opaque =
      !fixture.entries.length &&
      !("literal" in fixture && fixture.literal) &&
      !("legacyVisualReply" in fixture);
    if (opaque) {
      expect(parsed, fixture.name).toBeUndefined();
      expect(userMessageText(fixture.prompt).body, fixture.name).toBe(fixture.prompt);
    } else {
      expect(parsed, fixture.name).toBeDefined();
      const document = parsed?.runs ?? [];
      expect(expandedText(document), fixture.name).toBe(fixture.expanded);
      expect(inlineSummary(document), fixture.name).toBe(fixture.summary);
      expect(ids(pastedEntries(document)), fixture.name).toEqual(ids(fixture.entries));
      if (!("legacyVisualReply" in fixture))
        expect(parseInlinePastedText(encodeInlinePrompt(document))?.runs, fixture.name).toEqual(document);
    }
    if ("runs" in fixture && fixture.runs)
      expect(encodeInlinePrompt(runs(fixture.runs as FixtureRun[])), fixture.name).toBe(fixture.prompt);
  }
});

test("native and web clients share the visual context envelope", () => {
  for (const fixture of contextFixtures) {
    const message = userMessageText(fixture.prompt);
    expect(message.visualContexts).toEqual(fixture.contexts);
    if (!message.inline) expect(message.body).toBe(fixture.display ?? fixture.summary);
  }
});

test("user messages expose inline pastes, legacy pastes and attached files", () => {
  const id = "AAAABBBB-CCCC-4DDD-8EEE-000000000001";
  const inline = userMessageText(
    `Review <remotecoder_pasted_text_v2 id="${id}" bytes="11">\nline1\nline2\n</remotecoder_pasted_text_v2> please\n\nAttached files (uploaded to this host; use these absolute paths):\n- /tmp/a.txt`,
  );
  expect(inline.inline).toEqual([
    { type: "text", text: "Review " },
    { type: "paste", entry: { id, text: "line1\nline2" } },
    { type: "text", text: " please" },
  ]);
  expect(inline.filePaths).toEqual(["/tmp/a.txt"]);
  expect(userMessageCopyText(inline)).toBe("Review line1\nline2 please");

  const legacy = userMessageText(
    `Look\n\n<remotecoder_pasted_text_v1>\n[{"id":"${id}","text":"old paste"}]\n</remotecoder_pasted_text_v1>`,
  );
  expect(legacy.inline).toBeUndefined();
  expect(legacy.body).toBe("Look");
  expect(legacy.pasted).toEqual([{ id, text: "old paste" }]);

  const literal = userMessageText(
    '<remotecoder_literal_text_v2 bytes="7">\n<b>x</b\n</remotecoder_literal_text_v2>',
  );
  expect(literal.inline).toBeUndefined();
  expect(literal.body).toBe("<b>x</b");
});

test("pasted chips are titled by their first line within 40 characters", () => {
  expect(pastedTextTitle("  first line\nsecond")).toBe("first line");
  expect(pastedTextTitle("x".repeat(50))).toBe("x".repeat(40));
  expect(pastedTextTitle(" \n ")).toBe("Pasted text");
});
