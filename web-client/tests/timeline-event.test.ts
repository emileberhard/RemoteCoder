import { expect, test } from "bun:test";
import type { Item } from "../src/protocol/boundary";
import { timelineEvent } from "../src/ui/chat/transcript/timeline-event";

const item = (value: Record<string, unknown>) => value as unknown as Item;

test("commands are marked failed by status or a nonzero exit, with native titles", () => {
  const command = { type: "commandExecution", id: "c", command: "bun test", cwd: "/w", durationMs: 10 };
  expect(timelineEvent(item({ ...command, status: "completed", exitCode: 1 }))).toEqual({
    title: "Ran command",
    subtitle: "bun test (exit 1)",
    failed: true,
    running: false,
    details: [],
  });
  expect(timelineEvent(item({ ...command, status: "declined", exitCode: null }))?.failed).toBe(true);
  expect(timelineEvent(item({ ...command, status: "inProgress", exitCode: null }))).toMatchObject({
    subtitle: "bun test",
    failed: false,
    running: true,
  });
});

test("agent rows read as actions and link one receiver", () => {
  expect(
    timelineEvent(
      item({
        type: "collabAgentToolCall",
        id: "a",
        tool: "spawnAgent",
        status: "failed",
        receiverThreadIds: ["child"],
        prompt: "Review the diff",
      }),
    ),
  ).toMatchObject({
    title: "Spawned agent failed",
    subtitle: "Review the diff",
    failed: true,
    agentThreadId: "child",
  });
  expect(
    timelineEvent(
      item({
        type: "collabAgentToolCall",
        id: "w",
        tool: "wait",
        status: "completed",
        receiverThreadIds: ["a", "b"],
        prompt: null,
      }),
    ),
  ).toMatchObject({ title: "Waited for agents", subtitle: "2 agents" });
  expect(
    timelineEvent(
      item({
        type: "subAgentActivity",
        id: "s",
        kind: "completed",
        agentThreadId: "t",
        agentPath: "/root/explorer",
      }),
    ),
  ).toMatchObject({ title: "Agent finished", subtitle: "explorer", agentThreadId: "t" });
});

test("review, hook and failed tool rows render as readable events", () => {
  expect(
    timelineEvent(item({ type: "enteredReviewMode", id: "r", review: "current changes" })),
  ).toMatchObject({
    title: "Entered review mode",
    details: [{ label: "review", value: "current changes" }],
  });
  expect(
    timelineEvent(item({ type: "hookPrompt", id: "h", fragments: [{ text: " Run lint ", hookRunId: "1" }] })),
  ).toMatchObject({ title: "Hook prompt", subtitle: "Run lint" });
  expect(
    timelineEvent(item({ type: "hookPrompt", id: "h", fragments: [{ text: " ", hookRunId: "1" }] })),
  ).toBeUndefined();
  expect(
    timelineEvent(
      item({
        type: "dynamicToolCall",
        id: "d",
        namespace: null,
        tool: "fetch",
        status: "completed",
        success: false,
      }),
    ),
  ).toMatchObject({ title: "Tool call", subtitle: "fetch", failed: true });
});
