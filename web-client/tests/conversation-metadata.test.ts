import { afterEach, expect, test } from "bun:test";
import { RpcError } from "../src/gateway";
import { cleanupWorkspaces, header, MemoryStorage, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const address = { hostId: "mini", threadId: "shared" };
const saved = (fields: Record<string, unknown> = {}) => ({
  sessionID: "shared",
  modelID: "test-model",
  reasoningSelectionID: "automatic",
  fastModeEnabled: false,
  source: "selection",
  updatedAt: 1_700_000_100,
  serverRevision: 3,
  mutationId: "other",
  ...fields,
});

async function open(entries: unknown[], storage = new MemoryStorage()) {
  const { workspace, harness } = await setup(["mini"], storage);
  let updates: unknown[] = [];
  let respond: (params: Record<string, unknown>) => unknown = (params) => ({
    ...(params.selection as object),
    updatedAt: 1_700_000_200,
    serverRevision: (params.expectedRevision as number) + 1,
    mutationId: params.mutationId,
  });
  harness.handler = (method, params) => {
    if (method === "thread/read") return { thread: header() };
    if (method === "conversation/metadata/read") return { entries, revision: "r1" };
    if (method === "conversation/metadata/update") {
      updates.push(params);
      return respond(params);
    }
    if (method === "conversation/settings/update") return { status: "applied" };
  };
  await workspace.selectConversation(address);
  await new Promise((resolve) => setTimeout(resolve, 0));
  return {
    workspace,
    harness,
    updates: () => updates,
    reset: () => (updates = []),
    respondWith: (next: typeof respond) => (respond = next),
  };
}

test("a saved Automatic selection survives the thread reporting its resolved effort", async () => {
  const { workspace } = await open([saved()]);
  expect(workspace.draft).toMatchObject({ model: "test-model", effort: "" });
});

test("a saved effort for another model does not override the thread's", async () => {
  const { workspace } = await open([saved({ modelID: "other-model" })]);
  expect(workspace.draft.effort).toBe("high");
});

test("a picker change writes through metadata against the acknowledged revision", async () => {
  const { workspace, updates } = await open([saved()]);
  await workspace.chooseReasoning("high");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(updates()).toEqual([
    expect.objectContaining({
      selection: expect.objectContaining({
        sessionID: "shared",
        modelID: "test-model",
        reasoningSelectionID: "effort-high",
        source: "selection",
      }),
      expectedRevision: 3,
    }),
  ]);
  expect(workspace.metadataStatus).toEqual({ conflict: false, error: undefined });
});

test("a conflict preserves the local choice until Keep local or Use saved decides", async () => {
  const { workspace, updates, reset, respondWith } = await open([saved()]);
  respondWith(() => {
    throw new RpcError("Settings changed on another client.", -32009, {
      kind: "metadataConflict",
      current: saved({ reasoningSelectionID: "effort-low", serverRevision: 5 }),
    });
  });
  await workspace.chooseReasoning("high");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(workspace.metadataStatus?.conflict).toBe(true);
  expect(workspace.draft.effort).toBe("high");
  respondWith((params) => ({
    ...(params.selection as object),
    updatedAt: 1_700_000_300,
    serverRevision: 6,
    mutationId: params.mutationId,
  }));
  reset();
  await workspace.resolveMetadataConflict(true);
  expect(updates()).toEqual([
    expect.objectContaining({
      selection: expect.objectContaining({ reasoningSelectionID: "effort-high" }),
      expectedRevision: 5,
    }),
  ]);
  expect(workspace.metadataStatus?.conflict).toBe(false);
});

test("Use saved drops the local edit and restores the saved selection", async () => {
  const { workspace, harness, respondWith } = await open([saved()]);
  respondWith(() => {
    throw new RpcError("Settings changed on another client.", -32009, {
      kind: "metadataConflict",
      current: saved({ serverRevision: 5 }),
    });
  });
  await workspace.chooseReasoning("high");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(workspace.metadataStatus?.conflict).toBe(true);
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "conversation/metadata/read"
      ? { entries: [saved({ serverRevision: 5 })], revision: "r2" }
      : previous?.(method, params);
  await workspace.resolveMetadataConflict(false);
  expect(workspace.metadataStatus?.conflict).toBe(false);
  expect(workspace.draft.effort).toBe("");
});

test("a failed sync keeps the edit queued and Retry settings sync sends it", async () => {
  const storage = new MemoryStorage();
  const { workspace, updates, respondWith } = await open([saved()], storage);
  respondWith(() => {
    throw new Error("offline");
  });
  await workspace.chooseReasoning("high");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(workspace.metadataStatus?.error).toBe("Conversation settings could not be synchronized: offline");
  expect(storage.getItem('remotecoder.conversationMetadata.v1.["mini",null]')).toContain("effort-high");
  respondWith((params) => ({
    ...(params.selection as object),
    updatedAt: 1_700_000_300,
    serverRevision: 4,
    mutationId: params.mutationId,
  }));
  await workspace.retryMetadataSync();
  expect(workspace.metadataStatus?.error).toBeUndefined();
  expect(updates()).toHaveLength(2);
  expect(storage.getItem('remotecoder.conversationMetadata.v1.["mini",null]')).toBeNull();
});
