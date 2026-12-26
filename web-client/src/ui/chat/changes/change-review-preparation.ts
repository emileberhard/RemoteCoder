import { highlightedHTML, pathLanguage } from "../../../highlighting";
import { type DiffLine, diffHunks } from "../../../workspace/conversation-changes";

export type PreparedRow =
  | { kind: "gap"; key: number; hidden: number }
  | { kind: "line"; key: number; line: DiffLine; html: string; hiddenCharacters: number };
export type PreparedFile = { rows: PreparedRow[]; overBudget: boolean };

export const preparedLineBudget = 10_000;
const lineCharacters = 2_000;
const token = /\s+|[\p{L}\p{N}_]+|[^\s\p{L}\p{N}_]/gu;

export function prepareReviewFiles(
  files: readonly { patch: string; path: string }[],
  budget = preparedLineBudget,
): PreparedFile[] {
  let remaining = budget;
  return files.map(({ patch, path }) => {
    if (remaining <= 0) return { rows: [], overBudget: true };
    const prepared = rows(patch, pathLanguage(path));
    remaining -= prepared.length;
    return { rows: prepared, overBudget: false };
  });
}

function rows(patch: string, language: string | undefined): PreparedRow[] {
  const result: PreparedRow[] = [];
  let nextOld = 1;
  for (const { offset, oldStart, oldCount, lines } of diffHunks(patch)) {
    const first = oldCount ? oldStart : oldStart + 1;
    if (first > nextOld) result.push({ kind: "gap", key: offset, hidden: first - nextOld });
    nextOld = first + oldCount;
    const changed = new Map<number, string>();
    emphasize(lines, changed, language);
    for (const [index, line] of lines.entries()) {
      const characters = [...line.text];
      const shown =
        characters.length > lineCharacters ? characters.slice(0, lineCharacters).join("") : line.text;
      result.push({
        kind: "line",
        key: line.offset,
        line,
        html: changed.get(index) ?? highlightedHTML(shown, language),
        hiddenCharacters: Math.max(0, characters.length - lineCharacters),
      });
    }
  }
  return result;
}

function emphasize(lines: readonly DiffLine[], output: Map<number, string>, language: string | undefined) {
  let index = 0;
  while (index < lines.length) {
    if (lines[index]?.kind !== "deletion") {
      index++;
      continue;
    }
    const removed: number[] = [];
    while (lines[index]?.kind === "deletion") removed.push(index++);
    const added: number[] = [];
    while (lines[index]?.kind === "addition") added.push(index++);
    for (let pair = 0; pair < Math.min(removed.length, added.length); pair++) {
      const before = removed[pair];
      const after = added[pair];
      if (before === undefined || after === undefined) continue;
      const old = lines[before]?.text ?? "";
      const next = lines[after]?.text ?? "";
      if ([...old].length > lineCharacters || [...next].length > lineCharacters) continue;
      const segments = wordChange(old, next);
      if (!segments) continue;
      output.set(before, marked(segments.old, language));
      output.set(after, marked(segments.new, language));
    }
  }
}

type Segments = readonly [string, string, string];

export function wordChange(old: string, next: string): { old: Segments; new: Segments } | undefined {
  const a = old.match(token) ?? [];
  const b = next.match(token) ?? [];
  let prefix = 0;
  while (prefix < a.length && prefix < b.length && a[prefix] === b[prefix]) prefix++;
  let suffix = 0;
  while (
    suffix < a.length - prefix &&
    suffix < b.length - prefix &&
    a[a.length - 1 - suffix] === b[b.length - 1 - suffix]
  )
    suffix++;
  if (!prefix && !suffix) return;
  const split = (tokens: string[]): Segments => [
    tokens.slice(0, prefix).join(""),
    tokens.slice(prefix, tokens.length - suffix).join(""),
    tokens.slice(tokens.length - suffix).join(""),
  ];
  return { old: split(a), new: split(b) };
}

function marked([before, middle, after]: Segments, language: string | undefined) {
  return `${highlightedHTML(before, language)}${middle ? `<mark>${highlightedHTML(middle, language)}</mark>` : ""}${highlightedHTML(after, language)}`;
}
