import { forksAtTurnBoundaries } from "../../../workspace/conversation-header";
import type { Conversation, Row } from "../../../workspace/conversation-session";
import { userMessageText } from "../../../workspace/user-message-text";
import type { MessageEdit } from "../../../workspace/workspace";

export function editBases(conversation: Conversation, forksItems: boolean): ReadonlyMap<string, MessageEdit> {
  const bases = new Map<string, MessageEdit>();
  if (!forksAtTurnBoundaries(conversation.header, forksItems)) return bases;
  const turns: Row[][] = [];
  for (const row of conversation.rows) {
    const last = turns.at(-1);
    if (last?.[0]?.entry.turnId === row.entry.turnId) last.push(row);
    else turns.push([row]);
  }
  turns.forEach((turn, index) => {
    if (index === 0 && conversation.older !== null) return;
    const head = turn[0];
    const text = head && accepted(head) ? restorableText(head) : undefined;
    if (!head || text === undefined) return;
    const previous = turns[index - 1]?.[0]?.entry.turnId;
    const turnId = head.entry.turnId;
    if (previous === undefined) bases.set(head.entry.item.id, { turnId, lastTurnId: null, text });
    else if (conversation.turns.has(previous) && !previous.startsWith("submission-"))
      bases.set(head.entry.item.id, { turnId, lastTurnId: previous, text });
  });
  return bases;
}

function restorableText(row: Row): string | undefined {
  const item = row.entry.item;
  if (item.type !== "userMessage" || item.rcInput?.kind === "agent" || !item.content.length) return;
  if (item.rcInput && item.content[0]?.type === "text") return item.content[0].text;
  const parts: string[] = [];
  for (const input of item.content) {
    if (input.type !== "text") return;
    const message = userMessageText(input.text);
    if (message.questionReplies || message.filePaths.length || message.visualContexts.length) return;
    parts.push(
      message.inline
        ? message.inline.map((run) => (run.type === "text" ? run.text : run.entry.text)).join("")
        : [message.body, ...message.pasted.map((entry) => entry.text)].filter(Boolean).join("\n\n"),
    );
  }
  const text = parts.join("\n\n");
  return text.trim() ? text : undefined;
}

const accepted = (row: Row) =>
  !row.entry.turnId.startsWith("submission-") && (row.delivery === undefined || row.delivery === "admitted");
