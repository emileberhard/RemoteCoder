import type { Conversation, Row } from "../../../workspace/conversation-session";

export type CompactionPhase = Readonly<
  | { kind: "running" | "completed" | "interrupted" }
  | { kind: "failed"; message: string }
  | { kind: "unconfirmed"; statusKnown: boolean }
>;

export function compactionPhase(
  row: Row,
  conversation: Pick<Conversation, "turns" | "activeTurnId" | "newer">,
): CompactionPhase {
  if (row.entry.isComplete !== false) return { kind: "completed" };
  const turnId = row.entry.turnId;
  const status = conversation.turns.get(turnId);
  if (status?.status === "failed")
    return { kind: "failed", message: status.error ?? "Compaction failed. Try again." };
  if (status?.status === "interrupted") return { kind: "interrupted" };
  if (conversation.activeTurnId === turnId && conversation.newer === null) return { kind: "running" };
  return {
    kind: "unconfirmed",
    statusKnown: status !== undefined || typeof conversation.activeTurnId === "string",
  };
}

export const compactionTitle = (phase: CompactionPhase) =>
  phase.kind === "running"
    ? "Compacting context…"
    : phase.kind === "completed"
      ? "Context compacted"
      : phase.kind === "interrupted"
        ? "Compaction stopped"
        : phase.kind === "failed"
          ? "Couldn’t compact context"
          : "Compaction status unavailable";
