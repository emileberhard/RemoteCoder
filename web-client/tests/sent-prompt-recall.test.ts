import { expect, test } from "bun:test";
import { questionEnvelope } from "../src/protocol/boundary";
import type { Row } from "../src/workspace/conversation-session";
import { sentPrompts } from "../src/workspace/sent-prompt-recall";

const row = (id: string, item: Record<string, unknown>): Row =>
  ({
    steer: false,
    bytes: 0,
    revision: 0,
    entry: { turnId: "t", item: { id, ...item }, startedAtMs: null, completedAtMs: null, isComplete: true },
  }) as unknown as Row;
const user = (id: string, text: string) =>
  row(id, { type: "userMessage", content: [{ type: "text", text, text_elements: [] }] });

test("sent prompts walk newest first, skipping attachment-only messages, question replies and agent output", () => {
  const reply = questionEnvelope(
    {
      itemId: "q",
      turnId: "t",
      revision: 1,
      questions: [{ index: 0, title: "Pick", options: ["A"], resolution: "pending", answer: null }],
    } as never,
    { 0: "A" },
  );
  const rows = [
    user("1", "First prompt"),
    user("2", "Attached files (uploaded to this host; use these absolute paths):\n- /tmp/a.png"),
    row("3", { type: "agentMessage", text: "Done" }),
    user(
      "4",
      "Second prompt\n\nAttached files (uploaded to this host; use these absolute paths):\n- /tmp/b.png",
    ),
    user("5", reply),
    user("6", "Second prompt"),
  ];
  expect(sentPrompts(rows)).toEqual([
    [{ type: "text", text: "Second prompt" }],
    [{ type: "text", text: "First prompt" }],
  ]);
  expect(sentPrompts([])).toEqual([]);
});
