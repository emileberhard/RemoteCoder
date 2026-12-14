import { encodeInlinePrompt, type InlineRun, isBlank, normalizeRuns } from "./inline-pasted-text";

export type DraftPaste = Readonly<{ id: string; token: number; text: string }>;
export type DraftContent = Readonly<{ text: string; pastes: DraftPaste[] }>;

export const pasteChipThreshold = 1_500;
const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });

export function isChipPaste(text: string) {
  const trimmed = text.replace(/^\p{White_Space}+|\p{White_Space}+$/gu, "");
  let count = 0;
  for (const _ of graphemes.segment(trimmed)) if (++count >= pasteChipThreshold) return true;
  return false;
}

export const pasteToken = (paste: Pick<DraftPaste, "token">) => `[Pasted text #${paste.token}]`;

export function nextPasteToken(pastes: readonly DraftPaste[]) {
  return Math.max(0, ...pastes.map((paste) => paste.token)) + 1;
}

export function retainedPastes(text: string, pastes: readonly DraftPaste[]) {
  return pastes.filter((paste) => text.includes(pasteToken(paste)));
}

function locatedPastes(text: string, pastes: readonly DraftPaste[]) {
  const byToken = new Map(pastes.map((paste) => [pasteToken(paste), paste]));
  if (!byToken.size) return [];
  const locations: { start: number; end: number; paste: DraftPaste }[] = [];
  for (const match of text.matchAll(/\[Pasted text #[1-9][0-9]*\]/g)) {
    const paste = byToken.get(match[0]);
    if (paste) {
      locations.push({ start: match.index, end: match.index + match[0].length, paste });
      byToken.delete(match[0]);
    }
  }
  return locations;
}

export function pasteCoordinates(text: string, pastes: readonly DraftPaste[]) {
  const positions = locatedPastes(text, pastes);
  return {
    editor(offset: number) {
      let position = offset;
      for (const { start, end } of positions) {
        if (offset > start && offset < end) return undefined;
        if (offset >= end) position -= end - start - 1;
      }
      return position;
    },
    raw(offset: number) {
      let position = offset;
      for (const { start, end } of positions) {
        if (position <= start) break;
        position += end - start - 1;
      }
      return position;
    },
  };
}

export function draftRuns(text: string, pastes: readonly DraftPaste[]): InlineRun[] {
  const runs: InlineRun[] = [];
  let cursor = 0;
  for (const { start, end, paste } of locatedPastes(text, pastes)) {
    if (start > cursor) runs.push({ type: "text", text: text.slice(cursor, start) });
    runs.push({ type: "paste", entry: { id: paste.id, text: paste.text } });
    cursor = end;
  }
  if (cursor < text.length) runs.push({ type: "text", text: text.slice(cursor) });
  return normalizeRuns(runs);
}

export function draftPrompt(text: string, pastes: readonly DraftPaste[]) {
  const runs = draftRuns(text, pastes);
  return runs.some((run) => run.type === "paste") ? encodeInlinePrompt(runs) : text;
}

export function draftContent(runs: readonly InlineRun[], after: readonly DraftPaste[] = []): DraftContent {
  let token = nextPasteToken(after);
  const pastes: DraftPaste[] = [];
  const text = normalizeRuns(runs)
    .map((run) => {
      if (run.type === "text") return run.text;
      const paste = { id: crypto.randomUUID(), token: token++, text: run.entry.text };
      pastes.push(paste);
      return pasteToken(paste);
    })
    .join("");
  return { text, pastes };
}

export function appendContent(draft: DraftContent, addition: readonly InlineRun[]): DraftContent {
  const added = draftContent(addition, draft.pastes);
  return {
    text: [draft.text, added.text].filter((text) => text.length).join("\n"),
    pastes: [...draft.pastes, ...added.pastes],
  };
}

export function expandedDraftText(text: string, pastes: readonly DraftPaste[]) {
  return draftRuns(text, pastes)
    .map((run) => (run.type === "text" ? run.text : run.entry.text))
    .join("");
}

export function restorablePastes(value: unknown): DraftPaste[] | undefined {
  if (value === undefined) return [];
  if (!Array.isArray(value) || value.length > 256) return undefined;
  const pastes: DraftPaste[] = [];
  for (const entry of value) {
    if (
      typeof entry !== "object" ||
      entry === null ||
      typeof entry.id !== "string" ||
      typeof entry.text !== "string" ||
      isBlank(entry.text) ||
      !Number.isSafeInteger(entry.token) ||
      entry.token < 1
    )
      return undefined;
    pastes.push({ id: entry.id, token: entry.token, text: entry.text });
  }
  return pastes;
}
