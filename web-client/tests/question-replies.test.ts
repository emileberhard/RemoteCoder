import { expect, test } from "bun:test";
import { parseQuestionReplies, type QuestionRecord, questionEnvelope } from "../src/protocol/boundary";
import { userMessageCopyText, userMessageText } from "../src/workspace/user-message-text";

const record = {
  itemId: "call_1",
  turnId: "turn_1",
  revision: 1,
  questions: [
    { index: 0, title: "Which database?", options: ["Postgres"], resolution: "pending" },
    { index: 1, title: "Ship today?", options: [], resolution: "pending" },
  ],
} as unknown as QuestionRecord;

test("question reply envelopes show each answer under its question", () => {
  const envelope = questionEnvelope(record, { 0: "Postgres", 1: "Yes, after review" });
  expect(parseQuestionReplies(envelope)).toEqual([
    { itemId: "call_1", index: 0, question: "Which database?", answer: "Postgres" },
    { itemId: "call_1", index: 1, question: "Ship today?", answer: "Yes, after review" },
  ]);
  const message = userMessageText(
    `${envelope}\n\nAttached files (uploaded to this host; use these absolute paths):\n- /tmp/a.png`,
  );
  expect(message.questionReplies?.map((reply) => reply.answer)).toEqual(["Postgres", "Yes, after review"]);
  expect(message.filePaths).toEqual(["/tmp/a.png"]);
  expect(userMessageCopyText(message)).toBe("Postgres\n\nYes, after review");
});

test("desktop single-object replies decode and foreign entries are dropped", () => {
  const item = JSON.stringify(["request_user_input_async", "call_2", 0]);
  const single = `<send_user_message_question_reply>\n${JSON.stringify({ questionItemId: item, question: "Q", answer: "A" })}\n</send_user_message_question_reply>`;
  expect(parseQuestionReplies(single)).toEqual([{ itemId: "call_2", index: 0, question: "Q", answer: "A" }]);
  const foreign = `<send_user_message_question_reply>\n[{"questionItemId":"[\\"other\\",\\"x\\",0]","question":"Q","answer":"A"}]\n</send_user_message_question_reply>`;
  expect(parseQuestionReplies(foreign)).toEqual([]);
  expect(userMessageText(foreign).questionReplies).toBeUndefined();
  expect(
    parseQuestionReplies("<send_user_message_question_reply>\nnot json\n</send_user_message_question_reply>"),
  ).toBeUndefined();
  expect(parseQuestionReplies("plain text")).toBeUndefined();
});
