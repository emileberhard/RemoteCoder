import { expect, test } from "bun:test";
import { type QuestionRecord, questionEnvelope } from "../src/protocol/boundary";
import {
  answerTexts,
  deliveryDescription,
  preventsSend,
  questionDeliveries,
  questionFlow,
  selectOption,
  setFreeText,
  step,
} from "../src/ui/chat/questions/question-flow";
import type { Row } from "../src/workspace/conversation-session";

const record = {
  itemId: "q1",
  turnId: "t1",
  revision: 1,
  questions: [
    { index: 0, title: "Database?", options: ["Postgres", "SQLite"], resolution: "pending" },
    { index: 1, title: "Name?", options: [], resolution: "pending" },
  ],
} as unknown as QuestionRecord;

test("the first option is preselected, free text replaces it and clearing restores it", () => {
  let flow = questionFlow(record);
  expect(answerTexts(flow, record, [0, 1])).toBeUndefined();
  flow = setFreeText(flow, 1, "  rc  ");
  expect(answerTexts(flow, record, [0, 1])).toEqual({ 0: "Postgres", 1: "rc" });
  flow = selectOption(flow, 0, 1);
  flow = setFreeText(flow, 0, "MySQL");
  expect(answerTexts(flow, record, [0, 1])?.[0]).toBe("MySQL");
  flow = setFreeText(flow, 0, "");
  expect(answerTexts(flow, record, [0, 1])?.[0]).toBe("SQLite");
});

test("stepping stays within the answerable questions", () => {
  let flow = questionFlow(record);
  flow = step(flow, [0, 1], 1);
  expect(flow.current).toBe(1);
  expect(step(flow, [0, 1], 1).current).toBe(1);
  expect(step(flow, [0, 1], -1).current).toBe(0);
});

test("local answer submissions become delivery receipts for their question slots", () => {
  const envelope = questionEnvelope(record, { 0: "Postgres" });
  const row = (delivery: string, error?: string) =>
    ({
      entry: {
        turnId: "t2",
        item: { type: "userMessage", id: `c-${delivery}`, content: [{ type: "text", text: envelope }] },
      },
      delivery,
      error,
    }) as unknown as Row;
  const receipts = questionDeliveries([row("uncertain", "Connection lost."), row("failed")], "q1");
  expect(receipts.map((receipt) => [receipt.status, receipt.indices])).toEqual([
    ["uncertain", [0]],
    ["failed", [0]],
  ]);
  expect(receipts.map(deliveryDescription)).toEqual([
    "Delivery is uncertain. Connection lost.",
    "The answer was not accepted. You can retry.",
  ]);
  expect(receipts.map((receipt) => preventsSend(receipt, new Set()))).toEqual([true, false]);
  expect(preventsSend(receipts[0] as never, new Set(["c-uncertain"]))).toBe(false);
  expect(questionDeliveries([row("uncertain")], "other")).toEqual([]);
});

test("an answer anyway envelope can name dismissed slots but never answered ones", () => {
  const dismissed = {
    ...record,
    questions: [
      { ...record.questions[0], resolution: "dismissed" },
      { ...record.questions[1], resolution: "answered", answer: { text: "rc" } },
    ],
  } as unknown as QuestionRecord;
  expect(questionEnvelope(dismissed, { 0: "SQLite", 1: "other" })).toContain('"answer":"SQLite"');
  expect(questionEnvelope(dismissed, { 0: "SQLite", 1: "other" })).not.toContain('"answer":"other"');
});
