import { agentText } from "../../../protocol/agent-input";
import type { Row } from "../../../workspace/conversation-session";
import { foldSearchText } from "../../../workspace/search-text";
import { userMessageCopyText, userMessageText } from "../../../workspace/user-message-text";

const folded = new WeakMap<object, string | null>();

export function transcriptMatches(query: string, rows: readonly Row[]): string[] {
  const needle = foldSearchText(query.trim());
  if (!needle) return [];
  return rows.flatMap((row) => (foldedText(row)?.includes(needle) ? [row.entry.item.id] : []));
}

function foldedText(row: Row) {
  const item = row.entry.item;
  let text = folded.get(item);
  if (text === undefined) {
    const source = searchableText(row);
    text = source === undefined ? null : foldSearchText(source);
    folded.set(item, text);
  }
  return text;
}

function searchableText(row: Row): string | undefined {
  const item = row.entry.item;
  if (item.type === "agentMessage") return item.text;
  if (item.type !== "userMessage") return;
  if (item.rcInput?.kind === "agent") return agentText(item.rcInput.agent);
  if (item.rcInput && item.content[0]?.type === "text") return item.content[0].text;
  return item.content
    .flatMap((input) => {
      if (input.type !== "text") return [];
      const message = userMessageText(input.text);
      return [
        message.questionReplies
          ? message.questionReplies.map((reply) => `${reply.question}\n${reply.answer}`).join("\n\n")
          : userMessageCopyText(message),
      ];
    })
    .join("\n\n");
}
