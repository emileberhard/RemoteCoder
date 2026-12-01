import { highlightedHTML, pathLanguage } from "../../../highlighting";
import { type DiffLine, diffLines } from "../../../workspace/conversation-changes";

export type ReviewFileStatus =
  | { kind: "added" | "deleted" | "modified" }
  | { kind: "renamed" | "copied"; from: string };
export type PreparedRow =
  | { kind: "gap"; key: number; hidden?: number; section: string }
  | {
      kind: "line";
      key: number;
      line: DiffLine;
      html: string;
      hiddenCharacters: number;
      lacksFinalNewline: boolean;
    };
export type PreparedFile = {
  status: ReviewFileStatus;
  conflict: boolean;
  binary: boolean;
  modeChange?: { old: string; new: string };
  rows: PreparedRow[];
  overBudget: boolean;
};

export const preparedLineBudget = 10_000;
const lineCharacters = 2_000;
const hunk = /^(@{2,}) ((?:-\d+(?:,\d+)? )+)\+\d+(?:,\d+)? \1 ?(.*)$/;
const token = /\s+|[\p{L}\p{N}_]+|[^\s\p{L}\p{N}_]/gu;

export function prepareReviewFiles(
  files: readonly { patch: string; path?: string }[],
  budget = preparedLineBudget,
): PreparedFile[] {
  let remaining = budget;
  return files.map((file) => {
    const lines = diffLines(file.patch);
    const header = fileHeader(lines);
    if (remaining <= 0) return { ...header, rows: [], overBudget: true };
    remaining -= lines.length;
    return {
      ...header,
      rows: rows(lines, file.path ? pathLanguage(file.path) : undefined),
      overBudget: false,
    };
  });
}

function fileHeader(lines: readonly DiffLine[]) {
  let status: ReviewFileStatus = { kind: "modified" };
  let conflict = false;
  let binary = false;
  let oldMode: string | undefined;
  let newMode: string | undefined;
  for (const line of lines) {
    if (line.kind !== "header") continue;
    const text = line.text;
    if (hunk.test(text)) break;
    if (text.startsWith("* Unmerged path ")) conflict = true;
    else if (text.startsWith("new file mode")) status = { kind: "added" };
    else if (text.startsWith("deleted file mode")) status = { kind: "deleted" };
    else if (text.startsWith("rename from ")) status = { kind: "renamed", from: text.slice(12) };
    else if (text.startsWith("copy from ")) status = { kind: "copied", from: text.slice(10) };
    else if (text.startsWith("old mode ")) oldMode = text.slice(9);
    else if (text.startsWith("new mode ")) newMode = text.slice(9);
    else if (/^Binary files .* differ$/.test(text) || text === "GIT binary patch") binary = true;
  }
  return {
    status,
    conflict,
    binary,
    ...(oldMode && newMode ? { modeChange: { old: oldMode, new: newMode } } : {}),
  };
}

function rows(lines: readonly DiffLine[], language: string | undefined): PreparedRow[] {
  const result: PreparedRow[] = [];
  let nextOld = 1;
  let combined = false;
  const changed = new Map<number, string>();
  emphasize(lines, changed, language);
  for (const [index, line] of lines.entries()) {
    if (line.kind === "header") {
      const match = hunk.exec(line.text);
      if (match) {
        combined = (match[1]?.length ?? 2) > 2;
        const old = /-(\d+)(?:,(\d+))?/.exec(match[2] ?? "");
        const start = Number(old?.[1]);
        const length = old?.[2] === undefined ? 1 : Number(old[2]);
        const first = length === 0 ? start + 1 : start;
        const hidden = combined ? undefined : first - nextOld;
        nextOld = first + length;
        const section = match[3]?.trim() ?? "";
        if (hidden !== 0 || section)
          result.push({
            kind: "gap",
            key: line.offset,
            section,
            ...(hidden !== undefined ? { hidden } : {}),
          });
      } else if (line.text.startsWith("\\")) {
        const previous = result.at(-1);
        if (previous?.kind === "line") previous.lacksFinalNewline = true;
      }
      continue;
    }
    const characters = [...line.text];
    const shown =
      characters.length > lineCharacters ? characters.slice(0, lineCharacters).join("") : line.text;
    result.push({
      kind: "line",
      key: line.offset,
      line,
      html: changed.get(index) ?? highlightedHTML(shown, language),
      hiddenCharacters: Math.max(0, characters.length - lineCharacters),
      lacksFinalNewline: false,
    });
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
