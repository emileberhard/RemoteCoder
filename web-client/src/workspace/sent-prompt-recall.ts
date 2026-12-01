import type { UserInput } from "../protocol/generated/v2/UserInput";
import type { Row } from "./conversation-session";
import { expandedText } from "./inline-pasted-text";
import { type UserMessageText, userMessageText } from "./user-message-text";

const questionReplyStart = "<send_user_message_question_reply>";

export function userInputText(input: readonly UserInput[]) {
  return input.flatMap((value) => (value.type === "text" ? [value.text] : [])).join("\n\n");
}

export function composerText(message: UserMessageText): string | undefined {
  if (message.body.startsWith(questionReplyStart)) return undefined;
  const text = message.inline
    ? expandedText(message.inline)
    : [message.body, ...message.pasted.map((entry) => entry.text)].filter((part) => part.length).join("\n\n");
  return text.trim() ? text : undefined;
}

export function restorableComposerText(input: readonly UserInput[]): string | undefined {
  if (input.some((value) => value.type !== "text")) return undefined;
  const message = userMessageText(userInputText(input));
  if (message.filePaths.length || message.visualContexts.length) return undefined;
  return composerText(message);
}

export function sentPrompts(rows: readonly Row[]): string[] {
  const prompts: string[] = [];
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const item = rows[index]?.entry.item;
    if (item?.type !== "userMessage") continue;
    const text = composerText(userMessageText(userInputText(item.content as UserInput[])));
    if (text !== undefined && prompts.at(-1) !== text) prompts.push(text);
  }
  return prompts;
}
