import { decodeVisualContext, type VisualContext } from "./visual-context";

export type PastedTextEntry = Readonly<{ id: string; text: string }>;
export type InlineRun = Readonly<{ type: "text"; text: string } | { type: "paste"; entry: PastedTextEntry }>;
export type ParsedInlinePastedText = Readonly<{ runs: InlineRun[]; visualContexts: VisualContext[] }>;

const marker = "<remotecoder_";
const pasteStart = '<remotecoder_pasted_text_v2 id="';
const pasteEnd = "\n</remotecoder_pasted_text_v2>";
const literalStart = '<remotecoder_literal_text_v2 bytes="';
const literalEnd = "\n</remotecoder_literal_text_v2>";
const contextStart = '<remotecoder_visual_v1 bytes="';
const contextEnd = "\n</remotecoder_visual_v1>";
const replyStart = '<remotecoder_visual_reply_v1 turn="';
const replyEnd = "\n</remotecoder_visual_reply_v1>";
const maximumReplyBytes = 16 * 1024;
const literalTriggers = [
  "<remotecoder_pasted_text_v1>",
  "<remotecoder_pasted_text_v2",
  "<remotecoder_literal_text_v2",
  "<remotecoder_visual_reply_v1",
  "<remotecoder_visual_v1",
  "Attached files (uploaded to this host; use these absolute paths):",
];
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const digest = /^[0-9a-f]{64}$/;
const turnByte = /^[!#-;=?-~]+$/;
const encoder = new TextEncoder();

export const isBlank = (text: string) => /^\p{White_Space}*$/u.test(text);
const trimWhitespace = (text: string) => text.replace(/^\p{White_Space}+|\p{White_Space}+$/gu, "");
const trimTrailingBreaks = (text: string) => text.replace(/[ \t\r\n]+$/, "");
const utf8Length = (text: string) => encoder.encode(text).length;

export function normalizeRuns(runs: readonly InlineRun[]): InlineRun[] {
  const normalized: InlineRun[] = [];
  let text = "";
  const flush = () => {
    if (text) normalized.push({ type: "text", text });
    text = "";
  };
  for (const run of runs)
    if (run.type === "text") text += run.text;
    else if (isBlank(run.entry.text)) text += run.entry.text;
    else {
      flush();
      normalized.push(run);
    }
  flush();
  return normalized;
}

export const expandedText = (runs: readonly InlineRun[]) =>
  runs.map((run) => (run.type === "text" ? run.text : run.entry.text)).join("");

export const pastedEntries = (runs: readonly InlineRun[]) =>
  runs.flatMap((run) => (run.type === "paste" ? [run.entry] : []));

export const inlineSummary = (runs: readonly InlineRun[]) =>
  trimWhitespace(runs.map((run) => (run.type === "text" ? run.text : "[Pasted text]")).join(""));

export function pastedTextTitle(text: string) {
  const prefix = trimWhitespace([...text].slice(0, 40).join(""));
  return prefix ? (prefix.split(/\r\n|[\n\v\f\r\u0085\u2028\u2029]/)[0] ?? prefix) : "Pasted text";
}

export const needsInlineEscape = (text: string) => literalTriggers.some((trigger) => text.includes(trigger));

export function encodeInlineText(text: string, escapeLiteral = needsInlineEscape(text)) {
  return text && escapeLiteral
    ? `${literalStart}${utf8Length(text)}">
${text}${literalEnd}`
    : text;
}

export function encodeInlinePrompt(runs: readonly InlineRun[]) {
  return normalizeRuns(runs)
    .map((run) =>
      run.type === "text"
        ? encodeInlineText(run.text)
        : `${pasteStart}${run.entry.id.toUpperCase()}" bytes="${utf8Length(run.entry.text)}">
${run.entry.text}${pasteEnd}`,
    )
    .join("");
}

export function parseInlinePastedText(text: string): ParsedInlinePastedText | undefined {
  const byteCount = utf8Length(text);
  const runs: InlineRun[] = [];
  const visualContexts: VisualContext[] = [];
  const ids = new Set<string>();
  let cursor = 0;
  let search = 0;
  let recognized = false;
  for (let found = text.indexOf(marker, search); found >= 0; found = text.indexOf(marker, search)) {
    search = found + marker.length;
    let parsed: { run: InlineRun; next: number } | undefined;
    const context = text.startsWith(contextStart, found);
    if (text.startsWith(pasteStart, found)) {
      const entry = parseEntry(text, found + pasteStart.length, byteCount);
      if (entry) {
        const id = entry.entry.id.toLowerCase();
        if (ids.has(id)) return undefined;
        ids.add(id);
        parsed = { run: { type: "paste", entry: entry.entry }, next: entry.next };
      }
    } else if (text.startsWith(literalStart, found)) {
      const literal = parseLengthMarked(text, found + literalStart.length, literalEnd, byteCount);
      if (literal) parsed = { run: { type: "text", text: literal.payload }, next: literal.next };
    } else if (context) {
      const payload = parseLengthMarked(text, found + contextStart.length, contextEnd, byteCount);
      const decoded =
        payload && !payload.payload.includes("\n") ? decodeVisualContext(payload.payload) : undefined;
      if (payload && decoded) {
        visualContexts.push(decoded);
        parsed = { run: { type: "text", text: "" }, next: payload.next };
      }
    } else if (text.startsWith(replyStart, found)) {
      const reply = parseVisualReply(text, found + replyStart.length, byteCount);
      if (reply) parsed = { run: { type: "text", text: reply.payload }, next: reply.next };
    }
    if (!parsed) continue;
    if (cursor < found) {
      const prefix = text.slice(cursor, found);
      runs.push({ type: "text", text: context ? trimTrailingBreaks(prefix) : prefix });
    }
    runs.push(parsed.run);
    recognized = true;
    cursor = parsed.next;
    search = parsed.next;
  }
  if (!recognized) return undefined;
  if (cursor < text.length) runs.push({ type: "text", text: text.slice(cursor) });
  const last = runs.at(-1);
  if (visualContexts.length && last?.type === "text")
    runs[runs.length - 1] = { type: "text", text: trimTrailingBreaks(last.text) };
  return { runs: normalizeRuns(runs), visualContexts };
}

function parseEntry(text: string, start: number, byteCount: number) {
  const header = text.slice(start, start + 100);
  const headerEnd = header.indexOf(">\n");
  if (headerEnd < 0) return undefined;
  const fields = header.slice(0, headerEnd).split('"');
  const [id, separator, length, rest] = fields;
  if (
    fields.length !== 4 ||
    separator !== " bytes=" ||
    rest !== "" ||
    !id ||
    !uuid.test(id) ||
    length === undefined
  )
    return undefined;
  const payload = parsePayload(text, start + headerEnd + 2, length, pasteEnd, byteCount);
  if (!payload || isBlank(payload.payload)) return undefined;
  return { entry: { id, text: payload.payload }, next: payload.next };
}

function parseLengthMarked(text: string, start: number, closing: string, byteCount: number) {
  const header = text.slice(start, start + 14);
  const headerEnd = header.indexOf('">\n');
  if (headerEnd < 0) return undefined;
  return parsePayload(text, start + headerEnd + 3, header.slice(0, headerEnd), closing, byteCount);
}

function parseVisualReply(text: string, start: number, byteCount: number) {
  const header = text.slice(start, start + 228);
  const visual = header.indexOf('" visual="');
  if (visual < 0) return undefined;
  const bytes = header.indexOf('" bytes="', visual + 10);
  if (bytes < 0) return undefined;
  const headerEnd = header.indexOf('">\n', bytes + 9);
  if (headerEnd < 0) return undefined;
  const turn = header.slice(0, visual);
  if (!turn || turn.length > 128 || !turnByte.test(turn) || !digest.test(header.slice(visual + 10, bytes)))
    return undefined;
  const payload = parsePayload(
    text,
    start + headerEnd + 3,
    header.slice(bytes + 9, headerEnd),
    replyEnd,
    byteCount,
  );
  if (!payload || isBlank(payload.payload) || utf8Length(payload.payload) > maximumReplyBytes)
    return undefined;
  return payload;
}

function parsePayload(text: string, start: number, lengthText: string, end: string, byteCount: number) {
  if (lengthText.length > 10 || !/^[1-9][0-9]*$/.test(lengthText)) return undefined;
  const length = Number(lengthText);
  if (length > byteCount) return undefined;
  let bytes = 0;
  let boundary = start;
  while (bytes < length && boundary < text.length) {
    const point = text.codePointAt(boundary) ?? 0;
    bytes += point < 0x80 ? 1 : point < 0x800 ? 2 : point < 0x10000 ? 3 : 4;
    boundary += point > 0xffff ? 2 : 1;
  }
  if (bytes !== length || !text.startsWith(end, boundary)) return undefined;
  return { payload: text.slice(start, boundary), next: boundary + end.length };
}
