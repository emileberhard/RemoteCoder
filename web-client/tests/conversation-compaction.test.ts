import { afterEach, expect, test } from "bun:test";
import { parseSlashCommand, slashCommandSuggestions } from "../src/workspace/conversation-compaction";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("slash commands parse like native ComposerSlashCommand", () => {
  expect(parseSlashCommand("/compact")).toEqual({ kind: "command", command: "compact" });
  expect(parseSlashCommand(" /COMPACT ")).toEqual({ kind: "command", command: "compact" });
  expect(parseSlashCommand("/compact now")).toEqual({ kind: "unexpectedArguments", command: "compact" });
  expect(parseSlashCommand("/comp")).toEqual({ kind: "incomplete" });
  expect(parseSlashCommand("/frobnicate")).toEqual({ kind: "unsupported", name: "/frobnicate" });
  expect(parseSlashCommand("/usr/bin/env")).toEqual({ kind: "message" });
  expect(parseSlashCommand("/why does this fail")).toEqual({ kind: "message" });
  expect(slashCommandSuggestions("/").map((entry) => entry.invocation)).toEqual(["/compact"]);
  expect(slashCommandSuggestions("/compact x")).toEqual([]);
});

async function idle() {
  const result = await setup();
  await result.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  result.workspace.updateDraft({ model: "test-model", text: "/compact" });
  return result;
}

test("/compact dispatches thread/compact/start, clears the draft and blocks sending until the turn finishes", async () => {
  const { workspace, harness } = await idle();
  await workspace.send();
  expect(harness.calls.find((call) => call.method === "thread/compact/start")?.params).toEqual({
    threadId: "shared",
  });
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
  expect(workspace.draft.text).toBe("");
  expect(workspace.compaction?.phase).toEqual({ kind: "requesting" });
  workspace.updateDraft({ text: "Next" });
  await expect(workspace.send()).rejects.toThrow("Wait for compaction to finish");
  harness.emit("turn/started", { threadId: "shared", turn: { id: "c1" } });
  harness.emit("item/started", {
    threadId: "shared",
    turnId: "c1",
    item: { type: "contextCompaction", id: "i" },
  });
  expect(workspace.compaction?.phase).toEqual({ kind: "running" });
  harness.emit("item/completed", {
    threadId: "shared",
    turnId: "c1",
    item: { type: "contextCompaction", id: "i" },
  });
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "c1", status: "completed" } });
  expect(workspace.compaction?.phase).toEqual({ kind: "completed" });
  await workspace.send();
  expect(harness.calls.map((call) => call.method)).toContain("turn/start");
});

test("a stopped compaction unblocks sending and reports it", async () => {
  const { workspace, harness } = await idle();
  await workspace.send();
  harness.emit("turn/started", { threadId: "shared", turn: { id: "c1" } });
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "c1", status: "interrupted" } });
  expect(workspace.compaction?.phase).toEqual({ kind: "interrupted" });
  workspace.dismissCompaction();
  expect(workspace.compaction).toBeUndefined();
});

test("an unacknowledged compaction stays unconfirmed until a refresh confirms idle", async () => {
  const { workspace, harness } = await idle();
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "thread/compact/start"
      ? Promise.reject(new Error("Connection lost"))
      : previous?.(method, params);
  await expect(workspace.send()).rejects.toThrow("Connection lost");
  expect(workspace.compaction?.phase).toEqual({ kind: "unconfirmed" });
  expect(workspace.draft.text).toBe("/compact");
  await workspace.refreshCompactionStatus();
  expect(workspace.compaction?.phase.kind).toBe("failed");
});

test("unknown commands and Gemini compaction explain themselves", async () => {
  const { workspace, harness } = await idle();
  workspace.updateDraft({ text: "/frobnicate" });
  await expect(workspace.send()).rejects.toThrow("Unknown command /frobnicate");
  workspace.updateDraft({ text: "/compact please" });
  await expect(workspace.send()).rejects.toThrow("Use /compact on its own");
  expect(harness.calls.map((call) => call.method)).not.toContain("thread/compact/start");
});
