import { maximumDraftTextLength } from "./composer-draft-store";
import { gatewayUuid } from "./gateway-identity";

export const conversationFragment = "#/chat/conversation";

type ConversationLink = { gatewayId: string; draft: string } & (
  | { threadId: string; itemKey?: string }
  | { cwd: string }
);

export function conversationLink(fragment: string): ConversationLink {
  const invalid = new Error("Invalid conversation link.");
  if (!fragment.startsWith(`${conversationFragment}?`)) throw invalid;
  const values = new Map<string, string>();
  for (const pair of fragment.slice(conversationFragment.length + 1).split("&")) {
    const index = pair.indexOf("=");
    if (index < 1) throw invalid;
    const key = decodeURIComponent(pair.slice(0, index));
    if (values.has(key) || !["host", "thread", "cwd", "item", "draft"].includes(key)) throw invalid;
    values.set(key, decodeURIComponent(pair.slice(index + 1)));
  }
  const gatewayId = gatewayUuid(values.get("host"));
  const draft = values.get("draft") ?? "";
  if (draft.length > maximumDraftTextLength) throw new Error("The linked draft is too large.");
  const cwd = values.get("cwd");
  const threadId = values.get("thread");
  const itemKey = values.get("item");
  if (cwd !== undefined) {
    if (threadId !== undefined || itemKey !== undefined || !cwd.startsWith("/") || /\p{Cc}/u.test(cwd))
      throw invalid;
    return { gatewayId, cwd, draft };
  }
  if (!threadId || itemKey === "") throw invalid;
  return { gatewayId, threadId, itemKey, draft };
}
