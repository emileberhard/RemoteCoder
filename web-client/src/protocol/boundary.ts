import { type ConversationAddress, conversationKey } from "../execution-context";
import { type ProjectedInput, projectedInput } from "./agent-input";
import { providerForThread } from "./agent-provider";
import type { Model as CodexModel } from "./generated/v2/Model";
import type { QueuedSubmission as CodexQueuedSubmission } from "./generated/v2/QueuedSubmission";
import type { ThreadItem } from "./generated/v2/ThreadItem";
import type { ThreadItemEntry } from "./generated/v2/ThreadItemEntry";
import type { UserInput as CodexUserInput } from "./generated/v2/UserInput";

export type Provider = "codex" | "claude" | "antigravity";
export type Address = ConversationAddress;
export const addressKey = conversationKey;
export function codexDesktopLink(address: Address, switched: boolean): string | undefined {
  return !switched && providerForThread(address.threadId) === "codex"
    ? `codex://threads/${address.threadId}`
    : undefined;
}
export type Host = {
  id: string;
  name: string;
  url: string;
  cwd: string;
  credentialStatus: "notChecked" | "ready" | "unavailable";
};
export type UnknownItem = { type: "unknown"; id: string; wireType: string; payload: Record<string, unknown> };
export type VisualPublication = { digest: string; title: string; marker?: string };
export type ToolMedia = { path: string; mimeType: string; name?: string };
export const audioOnlyLabel = "[Audio recording — no transcript]";
export type DictationReference = Readonly<{ uploadId: string; sha256: string }>;
export type DictationInput = Readonly<{ type: "rcDictation"; text: string } & DictationReference>;
export type InputPart = CodexUserInput | DictationInput;
export type QueuedSubmission = Omit<CodexQueuedSubmission, "input"> & { input: InputPart[] };
export type DictationSupport = "direct" | "file" | "text";
export type DictationDelivery = Readonly<{
  ordinal: number;
  mode: "audio" | "file" | "text";
  reason?: string;
}>;
export type Model = CodexModel & { dictationInput?: DictationSupport };

export function dictationReference(value: Record<string, unknown>): DictationReference | undefined {
  const { uploadId, sha256 } = value;
  return typeof uploadId === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(uploadId) &&
    typeof sha256 === "string" &&
    /^[0-9a-f]{64}$/.test(sha256)
    ? { uploadId, sha256 }
    : undefined;
}

export function dictationDeliveries(value: unknown): DictationDelivery[] | undefined {
  if (value === undefined) return undefined;
  const seen = new Set<number>();
  const entries = array(value, 128).map((value): DictationDelivery => {
    const { ordinal, mode, reason } = object(value);
    if (
      typeof ordinal !== "number" ||
      !Number.isSafeInteger(ordinal) ||
      ordinal < 0 ||
      seen.has(ordinal) ||
      (mode !== "audio" && mode !== "file" && mode !== "text")
    )
      throw new Error("Invalid dictation delivery");
    seen.add(ordinal);
    return { ordinal, mode, ...(reason === undefined ? {} : { reason: string(reason) }) };
  });
  return entries;
}

export function inputParts(value: unknown): InputPart[] {
  return array(value, 128).map((value) => {
    const part = object(value);
    identifier(part.type);
    if (part.type === "text" || part.type === "rcDictation") string(part.text);
    if (part.type === "rcDictation" && !dictationReference(part))
      throw new Error("Invalid dictation upload reference");
    return part as InputPart;
  });
}

type UserMessage = Omit<Extract<ThreadItem, { type: "userMessage" }>, "content"> & {
  content: InputPart[];
  rcInput?: ProjectedInput;
  rcDictationDelivery?: DictationDelivery[];
  mergedClientIds?: readonly string[];
};
export type Item =
  | (Exclude<ThreadItem, { type: "userMessage" }> & {
      rcBashEdits?: ShellEdits;
      rcVisual?: VisualPublication;
      rcMedia?: ToolMedia[];
    })
  | (UserMessage & { rcVisual?: VisualPublication; rcMedia?: ToolMedia[] })
  | UnknownItem;
type FileEdit = Extract<ThreadItem, { type: "fileChange" }>["changes"][number];
export type ShellChange = Omit<FileEdit, "diff"> & {
  diff: string | null;
  rcOrigin?: string;
  rcPreviewOmitted?: boolean;
};
type ShellEdits = { changes: ShellChange[]; incomplete: boolean };
type EditedLines = Readonly<{ additions: number; deletions: number }>;
export type EditedFile = Readonly<{
  path: string;
  checkout: number;
  kind: "added" | "edited" | "deleted";
  lines?: EditedLines;
  hasPatch: boolean;
}>;
export type TurnEdits = Readonly<{
  turnId: string;
  revision: number;
  complete: boolean;
  checkouts: readonly string[];
  files: readonly EditedFile[];
  unlistedFiles: number;
  unlistedLines?: EditedLines;
}>;
export type Entry = Omit<ThreadItemEntry, "item"> & {
  item: Item;
  rcShellEdits?: ShellEdits;
  rcTurnEdits?: TurnEdits;
};

const editCount = (value: unknown) => {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0)
    throw new Error("Invalid edit count");
  return value;
};
const editFlag = (value: unknown) => {
  if (typeof value !== "boolean") throw new Error("Invalid edit record");
  return value;
};
const editLines = (value: unknown): EditedLines => {
  const lines = object(value);
  return { additions: editCount(lines.additions), deletions: editCount(lines.deletions) };
};
export function turnEdits(value: unknown): TurnEdits {
  const record = object(value);
  const checkouts = array(record.checkouts, 256).map((root) => identifier(root));
  return {
    turnId: identifier(record.turnId),
    revision: editCount(record.revision),
    complete: editFlag(record.complete),
    checkouts,
    files: array(record.files, 256).map((value) => {
      const file = object(value);
      const checkout = editCount(file.checkout);
      if (checkout >= checkouts.length) throw new Error("Unknown edit checkout");
      const { kind } = file;
      if (kind !== "added" && kind !== "edited" && kind !== "deleted") throw new Error("Invalid edit kind");
      return {
        path: identifier(file.path),
        checkout,
        kind,
        ...(file.lines != null ? { lines: editLines(file.lines) } : {}),
        hasPatch: editFlag(file.hasPatch),
      };
    }),
    unlistedFiles: editCount(record.unlistedFiles),
    ...(record.unlistedLines != null ? { unlistedLines: editLines(record.unlistedLines) } : {}),
  };
}

export function shellEdits(value: unknown): ShellEdits {
  const record = object(value);
  for (const entry of array(record.changes, 128)) {
    const change = object(entry);
    identifier(change.path);
    if (change.diff != null) string(change.diff);
    identifier(object(change.kind).type);
    if (change.rcOrigin != null) string(change.rcOrigin);
  }
  return { changes: record.changes as ShellChange[], incomplete: record.incomplete === true };
}
export type QuestionSlot = {
  index: number;
  title: string;
  options: string[];
  resolution: "pending" | "answered" | "dismissed" | "superseded";
  answer: { text: string } | null;
};
export type QuestionRecord = {
  askedAtMs?: number | null;
  itemId: string;
  turnId: string;
  revision: number;
  questions: QuestionSlot[];
};
export type Questions = {
  threadId: string;
  epoch: string;
  revision: number;
  coverage: "ready" | "catchingUp" | "unavailable";
  reason?: string;
  records: QuestionRecord[];
  pendingItemIds: string[] | null;
};
export type Receipt = { connection: number; sequence: number };
export type Frame = {
  receipt?: Receipt;
  rcClaudeLive?: { epoch: string; sequence: number };
  rcSequence?: number;
  id?: string | number;
  method?: string;
  params?: unknown;
  result?: unknown;
  error?: { code: number; message: string; data?: unknown };
};

export function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw new Error("Gateway sent an invalid object");
  return value as Record<string, unknown>;
}
export function string(value: unknown, name = "value"): string {
  if (typeof value !== "string" || value.length > 8 * 1024 * 1024)
    throw new Error(`Gateway sent an invalid ${name}`);
  return value;
}
export function identifier(value: unknown): string {
  const id = string(value, "identity");
  if (!id || id.length > 4096) throw new Error("Gateway identity is missing or too large");
  return id;
}
export function array(value: unknown, limit = 500): unknown[] {
  if (!Array.isArray(value) || value.length > limit)
    throw new Error("Gateway collection exceeds the supported limit");
  return value;
}
export function optionalString(value: unknown): string | null {
  return value == null ? null : string(value);
}
export function frame(value: unknown): Frame {
  const result = object(value);
  if (result.id !== undefined && typeof result.id !== "string" && typeof result.id !== "number")
    throw new Error("Invalid RPC identity");
  if (result.method !== undefined) identifier(result.method);
  if (result.rcClaudeLive !== undefined) {
    const marker = object(result.rcClaudeLive);
    identifier(marker.epoch);
    if (!Number.isSafeInteger(marker.sequence) || Number(marker.sequence) < 0)
      throw new Error("Invalid Claude live sequence");
  }
  if (
    result.rcSequence !== undefined &&
    (!Number.isSafeInteger(result.rcSequence) || Number(result.rcSequence) < 0)
  )
    throw new Error("Invalid notification sequence");
  if (result.error !== undefined) {
    const error = object(result.error);
    string(error.message);
    if (typeof error.code !== "number") throw new Error("Invalid RPC error");
  }
  return result as Frame;
}
const known = new Set([
  "userMessage",
  "hookPrompt",
  "agentMessage",
  "functionCallOutput",
  "plan",
  "reasoning",
  "commandExecution",
  "fileChange",
  "mcpToolCall",
  "dynamicToolCall",
  "collabAgentToolCall",
  "subAgentActivity",
  "webSearch",
  "imageView",
  "sleep",
  "imageGeneration",
  "enteredReviewMode",
  "exitedReviewMode",
  "contextCompaction",
]);
export function item(value: unknown): Item {
  const record = object(value);
  const id = identifier(record.id);
  const type = identifier(record.type);
  if (!known.has(type)) return { type: "unknown", id, wireType: type, payload: record };
  if (["agentMessage", "plan"].includes(type)) string(record.text);
  if (type === "userMessage") {
    const parts = inputParts(record.content);
    const delivery = dictationDeliveries(record.rcDictationDelivery);
    if (record.rcInput != null) {
      try {
        if (parts.length !== 1 || parts[0]?.type !== "text" || delivery) throw new Error("Mixed input");
        projectedInput(record.rcInput);
      } catch {
        const { rcInput: _, ...original } = record;
        return original as Item;
      }
    }
  }
  if (type === "reasoning") {
    for (const text of array(record.summary, 128)) string(text);
    for (const text of array(record.content, 128)) string(text);
  }
  if (type === "commandExecution") {
    string(record.command);
    if (record.rcBashEdits != null) record.rcBashEdits = shellEdits(record.rcBashEdits);
    string(record.cwd);
    identifier(record.status);
    if (record.aggregatedOutput != null) string(record.aggregatedOutput);
  }
  if (type === "fileChange")
    for (const change of array(record.changes, 128)) {
      const file = object(change);
      string(file.path);
      string(file.diff ?? "");
    }
  if (["mcpToolCall", "dynamicToolCall"].includes(type)) {
    identifier(record.tool);
    identifier(record.status);
    if (record.rcVisual != null) {
      const visual = object(record.rcVisual);
      if (!/^[0-9a-f]{64}$/.test(string(visual.digest))) throw new Error("Invalid visual digest");
      string(visual.title);
      if (visual.marker !== undefined) string(visual.marker);
    }
  }
  if (record.rcMedia != null)
    for (const value of array(record.rcMedia, 128)) {
      const media = object(value);
      string(media.path);
      string(media.mimeType);
      if (media.name != null) string(media.name);
    }
  return record as Item;
}

export function publishedVisual(item: Item): VisualPublication | undefined {
  if (item.type === "mcpToolCall" || item.type === "dynamicToolCall") return item.rcVisual;
  return undefined;
}
export function entry(value: unknown): Entry {
  const record = object(value);
  return {
    turnId: identifier(record.turnId),
    item: item(record.item),
    ...(record.rcShellEdits != null ? { rcShellEdits: shellEdits(record.rcShellEdits) } : {}),
    ...(record.rcTurnEdits != null ? { rcTurnEdits: turnEdits(record.rcTurnEdits) } : {}),
    startedAtMs: typeof record.startedAtMs === "number" ? record.startedAtMs : null,
    completedAtMs: typeof record.completedAtMs === "number" ? record.completedAtMs : null,
    isComplete: typeof record.isComplete === "boolean" ? record.isComplete : undefined,
    startedAtOrdinal: typeof record.startedAtOrdinal === "number" ? record.startedAtOrdinal : undefined,
  };
}
export function models(value: unknown): Model[] {
  return array(object(value).data, 200).map((value) => {
    const record = object(value);
    identifier(record.id);
    identifier(record.model);
    string(record.displayName);
    array(record.supportedReasoningEfforts, 16);
    return record as Model;
  });
}
export function questions(value: unknown, threadId: string): Questions {
  const record = object(
    array(object(value).threads, 16).find((value) => object(value).threadId === threadId),
  );
  if (!["ready", "catchingUp", "unavailable"].includes(String(record.coverage)))
    throw new Error("Invalid question coverage");
  if (record.coverage === "ready" && (!record.epoch || !Array.isArray(record.pendingItemIds)))
    throw new Error("Question coverage is incomplete");
  const records = array(record.records, 256).map((value) => {
    const candidate = object(value);
    identifier(candidate.itemId);
    if (
      candidate.askedAtMs != null &&
      (typeof candidate.askedAtMs !== "number" || !Number.isSafeInteger(candidate.askedAtMs))
    )
      throw new Error("Invalid question timestamp");
    identifier(candidate.turnId);
    if (typeof candidate.revision !== "number") throw new Error("Invalid question revision");
    array(candidate.questions, 128).forEach((slot, index) => {
      const question = object(slot);
      if (
        question.index !== index ||
        !["pending", "answered", "dismissed", "superseded"].includes(String(question.resolution))
      )
        throw new Error("Invalid question slot");
      identifier(question.title);
      for (const option of array(question.options, 128)) string(option);
      if (question.resolution === "answered") string(object(question.answer).text);
    });
    return candidate as QuestionRecord;
  });
  if (new Set(records.map((value) => value.itemId)).size !== records.length)
    throw new Error("Duplicate question record");
  return { ...record, records } as Questions;
}
export function questionEnvelope(record: QuestionRecord, answers: Record<number, string>) {
  const slots = record.questions.filter(
    (question) => question.resolution !== "answered" && answers[question.index]?.trim(),
  );
  if (!slots.length) throw new Error("Choose or write an answer first");
  return `<send_user_message_question_reply>\n${JSON.stringify(slots.map((question) => ({ questionItemId: JSON.stringify(["request_user_input_async", record.itemId, question.index]), question: question.title, answer: answers[question.index] })))}\n</send_user_message_question_reply>`;
}

export type QuestionReply = Readonly<{ itemId: string; index: number; question: string; answer: string }>;
const questionReplyOpen = "<send_user_message_question_reply>";
const questionReplyClose = "</send_user_message_question_reply>";

export function parseQuestionReplies(text: string): QuestionReply[] | undefined {
  const trimmed = text.replace(/^\p{White_Space}+|\p{White_Space}+$/gu, "");
  if (!trimmed.startsWith(questionReplyOpen) || !trimmed.endsWith(questionReplyClose)) return undefined;
  let decoded: unknown;
  try {
    decoded = JSON.parse(trimmed.slice(questionReplyOpen.length, trimmed.length - questionReplyClose.length));
  } catch {
    return undefined;
  }
  const entries = Array.isArray(decoded) ? decoded : [decoded];
  if (!entries.every((entry) => entry && typeof entry === "object" && !Array.isArray(entry)))
    return undefined;
  return entries.flatMap((entry) => {
    const item = questionItem(entry.questionItemId);
    return item && typeof entry.question === "string" && typeof entry.answer === "string"
      ? [{ ...item, question: entry.question, answer: entry.answer }]
      : [];
  });
}

function questionItem(raw: unknown) {
  if (typeof raw !== "string") return undefined;
  let parts: unknown;
  try {
    parts = JSON.parse(raw);
  } catch {
    return undefined;
  }
  if (!Array.isArray(parts) || parts.length !== 3) return undefined;
  const [tool, itemId, index] = parts;
  return tool === "request_user_input_async" &&
    typeof itemId === "string" &&
    Number.isSafeInteger(index) &&
    index >= 0
    ? { itemId, index: index as number }
    : undefined;
}
