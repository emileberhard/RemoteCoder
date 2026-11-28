import { expect, test } from "bun:test";
import fixture from "../../protocol-fixtures/attachments/pasted-text-v2-cases.json";
import { parseAttachedFiles } from "../src/workspace/attached-files";
import { parseVisualContexts } from "../src/workspace/visual-context";

test("visual replies display as their text while typed, pasted and malformed envelopes stay visible", () => {
  const cases = fixture.filter((value) => value.prompt.includes("<remotecoder_visual_reply_v1"));
  const opaque = (value: (typeof cases)[number]) => "literal" in value || value.entries.length > 0;
  expect(cases.filter(opaque).length).toBe(2);
  for (const value of cases)
    expect(parseVisualContexts(value.prompt).text).toBe(opaque(value) ? value.prompt : value.expanded);
});

import contextFixtures from "../../protocol-fixtures/attachments/visual-context-v1-cases.json";

test("native and web clients share the visual context envelope", () => {
  for (const fixture of contextFixtures) {
    const parsed = parseVisualContexts(parseAttachedFiles(fixture.prompt).body);
    expect(parsed.contexts).toEqual(fixture.contexts);
    if (!fixture.prompt.includes("<remotecoder_pasted_text_v2"))
      expect(parsed.text).toBe("display" in fixture ? fixture.display : fixture.summary);
  }
});
