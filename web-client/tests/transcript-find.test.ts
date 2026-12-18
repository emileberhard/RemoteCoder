import { expect, test } from "bun:test";
import { transcriptMatches } from "../src/ui/chat/transcript/transcript-find";
import type { Row } from "../src/workspace/conversation-session";

const row = (item: Record<string, unknown>) => ({ entry: { turnId: "t", item } }) as unknown as Row;
const rows = [
  row({ type: "userMessage", id: "u1", content: [{ type: "text", text: "Fix the Café menu" }] }),
  row({ type: "commandExecution", id: "c1", command: "grep cafe", status: "completed" }),
  row({ type: "agentMessage", id: "a1", text: "The **cafe** page now loads." }),
  row({
    type: "userMessage",
    id: "u2",
    content: [
      {
        type: "text",
        text: '<remotecoder_pasted_text_v2 id="00000000-0000-4000-8000-000000000001" bytes="11">\nhidden CAFE\n</remotecoder_pasted_text_v2>',
      },
    ],
  }),
];

test("matches message rows case- and diacritic-insensitively, in transcript order", () => {
  expect(transcriptMatches("  CAFÉ ", rows)).toEqual(["u1", "a1", "u2"]);
  expect(transcriptMatches("grep", rows)).toEqual([]);
  expect(transcriptMatches("   ", rows)).toEqual([]);
});

test("agent rows search only their delivered body and leave pasted XML intact", () => {
  const pasted = {
    type: "userMessage",
    id: "paste",
    content: [{ type: "text", text: "<agent_message>raw</agent_message>" }],
  };
  const delivered = {
    ...pasted,
    id: "delivery",
    rcInput: {
      kind: "agent",
      agent: {
        kind: "message",
        sender: { hostId: "host", threadId: "thread" },
        body: "Browser exited 0",
      },
    },
  };
  const items = [row(delivered), row(pasted)];
  expect(transcriptMatches("browser", items)).toEqual(["delivery"]);
  expect(transcriptMatches("agent_message", items)).toEqual(["paste"]);
});
