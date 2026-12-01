import { parseQuestionReplies, type QuestionReply } from "../protocol/boundary";
import { parseAttachedFiles } from "./attached-files";
import {
  expandedText,
  type InlineRun,
  isBlank,
  type PastedTextEntry,
  parseInlinePastedText,
  pastedEntries,
} from "./inline-pasted-text";
import type { VisualContext } from "./visual-context";

export type UserMessageText = Readonly<{
  body: string;
  pasted: PastedTextEntry[];
  filePaths: string[];
  inline?: InlineRun[];
  visualContexts: VisualContext[];
  questionReplies?: QuestionReply[];
}>;

const legacyStart = "<remotecoder_pasted_text_v1>\n";
const legacyEnd = "\n</remotecoder_pasted_text_v1>";
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function userMessageText(text: string): UserMessageText {
  const message = decodeUserMessage(text);
  const replies = parseQuestionReplies(message.body);
  return replies?.length ? { ...message, questionReplies: replies } : message;
}

function decodeUserMessage(text: string): UserMessageText {
  const files = parseAttachedFiles(text);
  const parsed = parseInlinePastedText(files.body);
  if (parsed) {
    const pasted = pastedEntries(parsed.runs);
    return {
      body: parsed.runs.map((run) => (run.type === "text" ? run.text : "")).join(""),
      pasted,
      filePaths: files.paths,
      ...(pasted.length ? { inline: parsed.runs } : {}),
      visualContexts: parsed.visualContexts,
    };
  }
  const legacy = parseLegacyPastedText(files.body);
  return {
    body: legacy?.body ?? files.body,
    pasted: legacy?.entries ?? [],
    filePaths: files.paths,
    visualContexts: [],
  };
}

export const userMessageCopyText = (message: UserMessageText) =>
  message.questionReplies
    ? message.questionReplies.map((reply) => reply.answer).join("\n\n")
    : message.inline
      ? expandedText(message.inline)
      : message.body;

export function firstLine(text: string) {
  const characters = [...text.replace(/^\p{White_Space}+/u, "")].slice(0, 121);
  const breakIndex = characters.findIndex((character) => /[\n\v\f\r\u0085\u2028\u2029]/.test(character));
  const line = breakIndex < 0 ? characters : characters.slice(0, breakIndex);
  return line.slice(0, 120).join("") + (line.length > 120 ? "…" : "");
}

export function lineCountLabel(text: string) {
  const lines = text ? (text.match(/\r\n|[\n\v\f\r\u0085\u2028\u2029]/g)?.length ?? 0) + 1 : 0;
  return `${lines} ${lines === 1 ? "line" : "lines"}`;
}

function parseLegacyPastedText(text: string) {
  if (!text.endsWith(legacyEnd)) return undefined;
  const start = text.lastIndexOf(legacyStart);
  if (start < 0 || (start > 0 && !text.slice(0, start).endsWith("\n\n"))) return undefined;
  const jsonStart = start + legacyStart.length;
  const jsonEnd = text.length - legacyEnd.length;
  if (jsonStart > jsonEnd) return undefined;
  let decoded: unknown;
  try {
    decoded = JSON.parse(text.slice(jsonStart, jsonEnd));
  } catch {
    return undefined;
  }
  if (!Array.isArray(decoded) || !decoded.length) return undefined;
  const entries: PastedTextEntry[] = [];
  const ids = new Set<string>();
  for (const value of decoded) {
    if (
      !value ||
      typeof value.id !== "string" ||
      !uuid.test(value.id) ||
      typeof value.text !== "string" ||
      isBlank(value.text) ||
      ids.has(value.id.toLowerCase())
    )
      return undefined;
    ids.add(value.id.toLowerCase());
    entries.push({ id: value.id, text: value.text });
  }
  return { body: text.slice(0, start).replace(/^\p{White_Space}+|\p{White_Space}+$/gu, ""), entries };
}
