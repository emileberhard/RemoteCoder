import type { InputPart } from "../protocol/boundary";
import type { Row } from "./conversation-session";
import { expandedText, type InlineRun, isBlank } from "./inline-pasted-text";
import { type UserMessageText, userMessageText } from "./user-message-text";
import type { VisualPin } from "./visual-context";

const questionReplyStart = "<send_user_message_question_reply>";

export function userInputText(input: readonly InputPart[]) {
  return input
    .flatMap((value) => (value.type === "text" || value.type === "rcDictation" ? [value.text] : []))
    .join(input.some((value) => value.type === "rcDictation") ? "" : "\n\n");
}

export function composerRuns(message: UserMessageText): InlineRun[] | undefined {
  if (message.body.startsWith(questionReplyStart)) return undefined;
  const runs: InlineRun[] = message.inline
    ? [...message.inline]
    : [
        {
          type: "text",
          text: [message.body, ...message.pasted.map((entry) => entry.text)]
            .filter((part) => part.length)
            .join("\n\n"),
        },
      ];
  return isBlank(expandedText(runs)) ? undefined : runs;
}

export function restorableComposerRuns(
  input: readonly InputPart[],
): { runs: InlineRun[]; visualPins: VisualPin[] } | undefined {
  if (input.some((value) => value.type !== "text")) return undefined;
  const message = userMessageText(userInputText(input));
  if (message.filePaths.length) return undefined;
  const visualPins = message.visualContexts.flatMap((context) =>
    context.pins.map((pin) => ({
      title: context.title,
      version: context.version,
      label: pin.label,
      selector: pin.selector,
    })),
  );
  const runs = composerRuns(message) ?? (visualPins.length ? [] : undefined);
  return runs && { runs, visualPins };
}

export function sentPrompts(rows: readonly Row[]): InlineRun[][] {
  const prompts: InlineRun[][] = [];
  let previous: string | undefined;
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const item = rows[index]?.entry.item;
    if (item?.type !== "userMessage") continue;
    const runs = composerRuns(userMessageText(userInputText(item.content)));
    if (!runs) continue;
    const expanded = expandedText(runs);
    if (expanded !== previous) prompts.push(runs);
    previous = expanded;
  }
  return prompts;
}
