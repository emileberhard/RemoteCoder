import { parseQuestionReplies, type QuestionRecord } from "../../../protocol/boundary";
import type { Row } from "../../../workspace/conversation-session";

export type FlowAnswer = Readonly<{ kind: "option"; option: number } | { kind: "text"; text: string }>;
export type QuestionFlow = Readonly<{
  answers: readonly (FlowAnswer | undefined)[];
  previous: readonly (number | undefined)[];
  current: number;
}>;
export type QuestionDelivery = Readonly<{
  id: string;
  status: "sending" | "admitted" | "uncertain" | "failed";
  indices: readonly number[];
  error?: string;
}>;

export function questionFlow(record: QuestionRecord): QuestionFlow {
  const answers = record.questions.map((slot): FlowAnswer | undefined =>
    slot.options.length ? { kind: "option", option: 0 } : undefined,
  );
  return {
    answers,
    previous: answers.map((answer) => (answer?.kind === "option" ? answer.option : undefined)),
    current: 0,
  };
}

export function selectOption(flow: QuestionFlow, index: number, option: number): QuestionFlow {
  return {
    ...flow,
    answers: flow.answers.map((answer, slot) => (slot === index ? { kind: "option", option } : answer)),
    previous: flow.previous.map((value, slot) => (slot === index ? option : value)),
  };
}

export function setFreeText(flow: QuestionFlow, index: number, text: string): QuestionFlow {
  const previous = flow.previous[index];
  return {
    ...flow,
    answers: flow.answers.map((answer, slot) =>
      slot !== index
        ? answer
        : text
          ? { kind: "text", text }
          : previous === undefined
            ? undefined
            : { kind: "option", option: previous },
    ),
  };
}

export const freeText = (flow: QuestionFlow, index: number) => {
  const answer = flow.answers[index];
  return answer?.kind === "text" ? answer.text : "";
};

export const isAnswered = (flow: QuestionFlow, index: number) => {
  const answer = flow.answers[index];
  return answer?.kind === "option" || (answer?.kind === "text" && answer.text.trim() !== "");
};

export function currentIndex(flow: QuestionFlow, indices: readonly number[]) {
  return indices.includes(flow.current) ? flow.current : (indices[0] ?? 0);
}

export function step(flow: QuestionFlow, indices: readonly number[], offset: number): QuestionFlow {
  const position = indices.indexOf(currentIndex(flow, indices)) + offset;
  const next = indices[position];
  return next === undefined ? flow : { ...flow, current: next };
}

export function answerTexts(
  flow: QuestionFlow,
  record: QuestionRecord,
  indices: readonly number[],
): Record<number, string> | undefined {
  if (!indices.length || !indices.every((index) => isAnswered(flow, index))) return;
  const texts: Record<number, string> = {};
  for (const index of indices) {
    const answer = flow.answers[index];
    texts[index] =
      answer?.kind === "option"
        ? (record.questions[index]?.options[answer.option] ?? "")
        : (answer?.text.trim() ?? "");
  }
  return texts;
}

export function questionDeliveries(rows: readonly Row[], itemId: string): QuestionDelivery[] {
  return rows.flatMap((row) => {
    const item = row.entry.item;
    if (item.type !== "userMessage" || !row.delivery) return [];
    const indices = item.content.flatMap((input) =>
      input.type === "text"
        ? (parseQuestionReplies(input.text) ?? [])
            .filter((reply) => reply.itemId === itemId)
            .map((reply) => reply.index)
        : [],
    );
    return indices.length
      ? [{ id: item.id, status: row.delivery, indices, ...(row.error ? { error: row.error } : {}) }]
      : [];
  });
}

export function deliveryDescription(delivery: QuestionDelivery) {
  switch (delivery.status) {
    case "sending":
      return "Sending answer…";
    case "admitted":
      return "Answer received; waiting for confirmation…";
    case "uncertain":
      return `Delivery is uncertain. ${delivery.error ?? "Check status before sending again."}`;
    case "failed":
      return `The answer was not accepted. ${delivery.error ?? "You can retry."}`;
  }
}

export const preventsSend = (delivery: QuestionDelivery, allowed: ReadonlySet<string>) =>
  delivery.status !== "failed" && !allowed.has(delivery.id);
