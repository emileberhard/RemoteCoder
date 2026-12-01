export type SlashCommand = "compact";
export type SlashCommandInput =
  | { kind: "message" }
  | { kind: "command"; command: SlashCommand }
  | { kind: "incomplete" }
  | { kind: "unsupported"; name: string }
  | { kind: "unexpectedArguments"; command: SlashCommand };

export const slashCommands = [
  {
    command: "compact" as SlashCommand,
    invocation: "/compact",
    title: "Compact conversation",
    summary: "Summarize context to make room for what’s next.",
  },
] as const;

export function parseSlashCommand(input: string): SlashCommandInput {
  const text = input.trim();
  if (!text.startsWith("/")) return { kind: "message" };
  const [name = "", ...rest] = text.split(/\s+/);
  const lowered = name.toLowerCase();
  const exact = slashCommands.find((entry) => entry.invocation === lowered);
  if (exact)
    return rest.length
      ? { kind: "unexpectedArguments", command: exact.command }
      : { kind: "command", command: exact.command };
  if (!rest.length && slashCommands.some((entry) => entry.invocation.startsWith(lowered)))
    return { kind: "incomplete" };
  if (name.slice(1).includes("/") || rest.length) return { kind: "message" };
  return { kind: "unsupported", name };
}

export function slashCommandSuggestions(input: string) {
  const text = input.trim().toLowerCase();
  if (!text.startsWith("/") || /\s/.test(text)) return [];
  return slashCommands.filter((entry) => entry.invocation.startsWith(text));
}

export function slashCommandError(input: SlashCommandInput) {
  if (input.kind === "unsupported") return `Unknown command ${input.name}. Type / to see available commands.`;
  if (input.kind === "unexpectedArguments") return "Use /compact on its own.";
  if (input.kind === "incomplete") return "Choose a command before sending";
  return undefined;
}

export type CompactionPhase =
  | { kind: "requesting" }
  | { kind: "running" }
  | { kind: "completed" }
  | { kind: "interrupted" }
  | { kind: "failed"; message: string }
  | { kind: "unconfirmed" };

export type Compaction = Readonly<{
  requestId?: string;
  turnId?: string;
  phase: CompactionPhase;
  turnFinished: boolean;
}>;

const active = (compaction: Compaction) =>
  compaction.phase.kind === "requesting" || compaction.phase.kind === "running";
const awaitsTurnOutcome = (compaction: Compaction) =>
  active(compaction) ||
  compaction.phase.kind === "unconfirmed" ||
  (compaction.phase.kind === "completed" && !compaction.turnFinished);
export const compactionBlocksSending = (compaction: Compaction | undefined) =>
  compaction?.requestId !== undefined && awaitsTurnOutcome(compaction);

export class ConversationCompactions {
  private readonly compactions = new Map<string, Compaction>();

  get(key: string) {
    return this.compactions.get(key);
  }
  begin(key: string) {
    if (compactionBlocksSending(this.compactions.get(key))) return undefined;
    const requestId = crypto.randomUUID();
    this.compactions.set(key, { requestId, phase: { kind: "requesting" }, turnFinished: false });
    this.bound();
    return requestId;
  }
  requestFailed(key: string, requestId: string, message: string, uncertain: boolean) {
    const current = this.compactions.get(key);
    if (
      current?.requestId !== requestId ||
      !compactionBlocksSending(current) ||
      current.phase.kind === "completed"
    )
      return;
    this.compactions.set(key, {
      ...current,
      phase: uncertain ? { kind: "unconfirmed" } : { kind: "failed", message },
    });
  }
  idleConfirmed(key: string, requestId: string) {
    const current = this.compactions.get(key);
    if (current?.requestId !== requestId || !compactionBlocksSending(current)) return;
    this.compactions.set(key, {
      ...current,
      turnFinished: true,
      phase:
        current.phase.kind === "completed"
          ? current.phase
          : {
              kind: "failed",
              message: "Compaction result could not be confirmed. You can continue or try again.",
            },
    });
  }
  dismiss(key: string) {
    if (!compactionBlocksSending(this.compactions.get(key))) this.compactions.delete(key);
  }
  observe(key: string, method: string, params: Record<string, unknown>) {
    const current = this.compactions.get(key);
    const turn = params.turn as Record<string, unknown> | undefined;
    const turnId =
      typeof params.turnId === "string" ? params.turnId : typeof turn?.id === "string" ? turn.id : undefined;
    if (!turnId) return;
    if (method === "turn/started") {
      if (current?.requestId && !current.turnId && compactionBlocksSending(current))
        this.compactions.set(key, { ...current, turnId });
      return;
    }
    if (method === "item/started" || method === "item/completed") {
      const item = params.item as Record<string, unknown> | undefined;
      if (item?.type !== "contextCompaction") return;
      if (current && compactionBlocksSending(current) && current.turnId && current.turnId !== turnId) return;
      const requestId =
        current && (compactionBlocksSending(current) || current.turnId === turnId)
          ? current.requestId
          : undefined;
      if (method === "item/started" && current?.turnId === turnId && current.phase.kind === "completed")
        return;
      this.compactions.set(key, {
        ...(requestId ? { requestId } : {}),
        turnId,
        phase: { kind: method === "item/completed" ? "completed" : "running" },
        turnFinished: false,
      });
      this.bound();
      return;
    }
    if (method !== "turn/completed" || !current || current.turnId !== turnId || !awaitsTurnOutcome(current))
      return;
    const status = turn?.status;
    const error = turn?.error as Record<string, unknown> | null | undefined;
    this.compactions.set(key, {
      ...current,
      turnFinished: true,
      phase:
        current.phase.kind === "completed"
          ? current.phase
          : status === "failed"
            ? {
                kind: "failed",
                message: typeof error?.message === "string" ? error.message : "Compaction failed. Try again.",
              }
            : status === "interrupted"
              ? { kind: "interrupted" }
              : { kind: "unconfirmed" },
    });
  }
  private bound() {
    for (const [key, compaction] of this.compactions) {
      if (this.compactions.size <= 64) return;
      if (!compactionBlocksSending(compaction)) this.compactions.delete(key);
    }
  }
}
