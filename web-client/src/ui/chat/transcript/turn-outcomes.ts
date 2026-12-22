import { publishedVisual } from "../../../protocol/boundary";
import type { Conversation, Row } from "../../../workspace/conversation-session";
import { isTimelineEvent } from "./timeline-segments";

export type TurnOutcome = Readonly<{ kind: "failed" | "noReply"; text: string }>;

export function turnOutcomes(
  conversation: Pick<Conversation, "rows" | "turns" | "activeTurnId" | "older" | "newer">,
): ReadonlyMap<string, TurnOutcome> {
  const turns = new Map<string, Row[]>();
  for (const row of conversation.rows) {
    const rows = turns.get(row.entry.turnId) ?? [];
    rows.push(row);
    turns.set(row.entry.turnId, rows);
  }
  const cut = conversation.newer !== null ? conversation.rows.at(-1)?.entry.turnId : undefined;
  const first = conversation.rows[0]?.entry;
  const partial =
    conversation.older !== null && first?.item.type !== "userMessage" ? first?.turnId : undefined;
  const outcomes = new Map<string, TurnOutcome>();
  for (const [turnId, rows] of turns) {
    const status = conversation.turns.get(turnId);
    if (!status || turnId === cut || turnId === conversation.activeTurnId) continue;
    if (status.status === "failed")
      outcomes.set(turnId, { kind: "failed", text: status.error ?? "The agent stopped with an error." });
    else if (status.status === "completed" && status.observedLive && turnId !== partial && !hasReply(rows))
      outcomes.set(turnId, { kind: "noReply", text: "The agent finished without a reply." });
  }
  return outcomes;
}

function hasReply(rows: Row[]) {
  const answered = rows.some((row) => {
    const item = row.entry.item;
    return (
      (item.type === "agentMessage" && !(item.delivery === "async" && item.questions)) ||
      publishedVisual(item) !== undefined
    );
  });
  return (
    answered ||
    (rows.some((row) => row.entry.item.type === "contextCompaction") && !rows.some(isTimelineEvent))
  );
}
