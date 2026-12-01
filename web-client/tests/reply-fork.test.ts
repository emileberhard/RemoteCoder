import { afterEach, expect, test } from "bun:test";
import { Workspace } from "../src/workspace/workspace";
import { cleanupWorkspaces, Harness, header, host, setup, workspaces } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("forking a reply uses its exact completed turn and opens the returned conversation", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.handler = (method) =>
    method === "thread/turns/list"
      ? { data: [{ id: "old", status: "completed" }], nextCursor: null }
      : method === "thread/fork"
        ? { thread: header("forked") }
        : undefined;
  await workspace.forkFrom({ hostId: "mini", threadId: "shared" }, "old");
  expect(harness.calls.find((call) => call.method === "thread/fork")?.params).toEqual({
    threadId: "shared",
    lastTurnId: "old",
  });
  expect(workspace.selectedConversation?.address).toMatchObject({ hostId: "mini", threadId: "forked" });
});

test("failed, active and unavailable turn cutoffs do not create a fork", async () => {
  for (const status of ["failed", "inProgress", "interrupted", "unknown"]) {
    const { workspace, harness } = await setup();
    await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
    harness.handler = (method) =>
      method === "thread/turns/list" ? { data: [{ id: "old", status }], nextCursor: null } : undefined;
    await expect(workspace.forkFrom({ hostId: "mini", threadId: "shared" }, "old")).rejects.toThrow(
      "Only a completed turn",
    );
    expect(harness.calls.some((call) => call.method === "thread/fork")).toBe(false);
  }
});

test("forking from a mid-turn reply names its item without requiring a finished turn", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.handler = (method) => (method === "thread/fork" ? { thread: header("forked") } : undefined);
  const reads = () =>
    harness.calls.filter((call) => call.method === "thread/turns/list" && call.params.threadId === "shared")
      .length;
  const before = reads();
  await workspace.forkFrom({ hostId: "mini", threadId: "shared" }, "running", "msg-1");
  expect(reads()).toBe(before);
  expect(harness.calls.find((call) => call.method === "thread/fork")?.params).toEqual({
    threadId: "shared",
    lastTurnId: "running",
    lastItemId: "msg-1",
  });
});

test("Edit as Fork opens a new draft that forks after the previous turn when sent", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.editAsFork({ hostId: "mini", threadId: "shared" }, "Try again", "t1");
  expect(workspace.selectedConversation).toBeUndefined();
  expect(workspace.draft).toMatchObject({
    text: "Try again",
    forkPoint: { threadId: "shared", lastTurnId: "t1" },
  });
  harness.handler = (method) =>
    method === "thread/fork"
      ? { thread: header("forked") }
      : method === "turn/start"
        ? { turn: { id: "new-turn" } }
        : undefined;
  await workspace.send();
  expect(harness.calls.some((call) => call.method === "thread/start")).toBe(false);
  expect(harness.calls.find((call) => call.method === "thread/fork")?.params).toEqual({
    threadId: "shared",
    lastTurnId: "t1",
  });
  expect(harness.calls.find((call) => call.method === "turn/start")?.params.threadId).toBe("forked");
  expect(workspace.draft.forkPoint).toBeUndefined();
});

test("a host without item forks keeps whole-turn forks and refuses a mid-turn cut", async () => {
  let harness: Harness | undefined;
  const workspace = new Workspace((_host, event) => {
    harness = new Harness(event);
    harness.codexItemFork = false;
    return harness;
  });
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  await workspace.refreshHost("mini");
  const address = { hostId: "mini", threadId: "shared" };
  await workspace.selectConversation(address);
  expect(workspace.supportsItemForks(address)).toBe(false);
  await expect(workspace.forkFrom(address, "running", "msg-1")).rejects.toThrow("can't fork from a message");
  expect(harness?.calls.some((call) => call.method === "thread/fork")).toBe(false);
});
