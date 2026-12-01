import { object } from "../protocol/boundary";
export type ConversationTokenUsage = Readonly<{
  last: Readonly<{ totalTokens: number }>;
  total: Readonly<{ totalTokens: number }>;
  modelContextWindow: number | null;
}>;

export type ContextWindowUsage = Readonly<{
  usedTokens: number;
  contextWindow: number;
  usedFraction: number;
  usedPercent: number;
  level: "normal" | "amber" | "red";
}>;

export function contextWindowUsage(
  usage: ConversationTokenUsage | undefined,
): ContextWindowUsage | undefined {
  if (!usage || usage.modelContextWindow === null || usage.modelContextWindow <= 0) return undefined;
  const contextWindow = usage.modelContextWindow;
  const usedTokens = Math.min(contextWindow, Math.max(0, usage.last.totalTokens));
  const usedFraction = usedTokens / contextWindow;
  const usedPercent = Math.round(usedFraction * 100);
  return {
    usedTokens,
    contextWindow,
    usedFraction,
    usedPercent,
    level: usedPercent >= 90 ? "red" : usedPercent >= 75 ? "amber" : "normal",
  };
}

export function threadTokenUsage(value: unknown): ConversationTokenUsage {
  const record = object(value);
  const tokens = (value: unknown): ConversationTokenUsage["last"] => {
    const source = object(value);
    const number = (key: string) => {
      const value = source[key];
      if (typeof value !== "number" || !Number.isSafeInteger(value)) throw new Error("Invalid token usage");
      return value;
    };
    return { totalTokens: number("totalTokens") };
  };
  const window = record.modelContextWindow;
  if (window != null && (typeof window !== "number" || !Number.isSafeInteger(window)))
    throw new Error("Invalid model context window");
  return {
    total: tokens(record.total),
    last: tokens(record.last),
    modelContextWindow: window == null ? null : Number(window),
  };
}

type TokenUsageRecord = Readonly<{ turnId: string; usage: ConversationTokenUsage }>;
const maximumTokenUsageRecords = 64;
const tokenUsageStorageKey = "remotecoder.tokenUsage.v1";

export class TokenUsageRecords {
  private records: Map<string, TokenUsageRecord>;
  private persistence?: ReturnType<typeof setTimeout>;

  constructor(private readonly storage: Storage | undefined) {
    this.records = this.restore();
  }

  record(conversationKey: string, turnId: string, usage: ConversationTokenUsage) {
    this.records.delete(conversationKey);
    this.records.set(conversationKey, { turnId, usage });
    for (const oldest of this.records.keys()) {
      if (this.records.size <= maximumTokenUsageRecords) break;
      this.records.delete(oldest);
    }
    clearTimeout(this.persistence);
    this.persistence = setTimeout(() => this.flush(), 1000);
  }
  restored(conversationKey: string, newestTurnId: string | undefined) {
    const record = this.records.get(conversationKey);
    return record && newestTurnId === record.turnId ? record.usage : undefined;
  }
  flush() {
    clearTimeout(this.persistence);
    this.persistence = undefined;
    try {
      this.storage?.setItem(tokenUsageStorageKey, JSON.stringify([...this.records]));
    } catch {
      return;
    }
  }

  private restore() {
    const records = new Map<string, TokenUsageRecord>();
    try {
      const saved = JSON.parse(this.storage?.getItem(tokenUsageStorageKey) ?? "[]");
      if (!Array.isArray(saved)) return records;
      for (const entry of saved.slice(-maximumTokenUsageRecords)) {
        if (!Array.isArray(entry) || typeof entry[0] !== "string" || typeof entry[1]?.turnId !== "string")
          continue;
        records.set(entry[0], { turnId: entry[1].turnId, usage: threadTokenUsage(entry[1].usage) });
      }
    } catch {
      return new Map<string, TokenUsageRecord>();
    }
    return records;
  }
}
