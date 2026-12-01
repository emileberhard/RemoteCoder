import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const address = { hostId: "mini", threadId: "shared" };
const usage = { total: { totalTokens: 9000 }, last: { totalTokens: 50_000 }, modelContextWindow: 100_000 };
const history = (turnId: string) => ({
  data: [{ turnId, isComplete: true, item: { type: "agentMessage", id: `a-${turnId}`, text: "Done" } }],
  nextCursor: null,
});

async function reopen(storage: MemoryStorage, newestTurn: string) {
  const { workspace, harness } = await setup(["mini"], storage);
  harness.handler = (method) => (method === "thread/items/list" ? history(newestTurn) : undefined);
  await workspace.selectConversation(address);
  return { workspace, harness };
}

test("a reopened conversation restores the gauge only while its newest turn matches the recorded usage", async () => {
  const storage = new MemoryStorage();
  const first = await reopen(storage, "t1");
  first.harness.emit("thread/tokenUsage/updated", { threadId: "shared", turnId: "t1", tokenUsage: usage });
  expect(first.workspace.contextWindowUsage?.usedPercent).toBe(50);
  first.workspace.dispose();

  expect((await reopen(storage, "t1")).workspace.contextWindowUsage?.usedPercent).toBe(50);
  expect((await reopen(storage, "t2")).workspace.contextWindowUsage).toBeUndefined();
});
