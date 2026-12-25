import { afterEach, expect, test } from "bun:test";
import attachedFiles from "../../protocol-fixtures/attached-files-block.json";
import { executionTarget, targetKey } from "../src/execution-context";
import { RpcError } from "../src/gateway";
import { type Address, addressKey } from "../src/protocol/boundary";
import { displayDeliveries } from "../src/workspace/submission-input";
import type { VisualPin } from "../src/workspace/visual-context";
import { Workspace } from "../src/workspace/workspace";

import {
  activity,
  cleanupWorkspaces,
  deferred,
  enrollmentId,
  Harness,
  header,
  host,
  MemoryStorage,
  model,
  setup,
  setupClaude,
  setupContexts,
  workspaces,
} from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test.each(["send", "queue"] as const)(
  "%s still submits a short draft when other drafts exceed the document restore limit",
  async (mode) => {
    const storage = new MemoryStorage();
    const { workspace, harness } = await setup(["mini"], storage);
    for (let index = 0; index < 5; index += 1) {
      const key = addressKey({ hostId: "mini", threadId: `other-${index}` });
      workspace.updateDraft({ text: "a".repeat(index === 0 ? 213_000 : 209_000) }, key);
    }
    await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
    workspace.updateDraft({ text: "Short prompt" });
    workspace.flushDrafts();
    expect(storage.getItem("remotecoder.web.drafts.v1")?.length).toBeGreaterThan(1024 * 1024);
    await workspace.send(mode);
    const request = harness.calls.find(
      (call) => call.method === (mode === "queue" ? "thread/queue/add" : "turn/start"),
    );
    expect(request?.params).toMatchObject({
      threadId: "shared",
      input: [{ type: "text", text: "Short prompt" }],
    });
  },
);

test("ultrafast readback survives browser changes and dispatch until Fast is explicitly changed", async () => {
  let harness: Harness | undefined;
  const workspace = new Workspace((_host, event) => (harness = new Harness(event)), new MemoryStorage());
  workspaces.push(workspace);
  workspace.configureHosts([host("mini")]);
  if (!harness) throw new Error("Missing gateway");
  const capable = { ...model, serviceTiers: [{ id: "fast" }, { id: "ultrafast" }] };
  const second = { ...capable, id: "second", model: "second", displayName: "Second" };
  const limited = {
    ...capable,
    id: "limited",
    model: "limited",
    displayName: "Limited",
    serviceTiers: [{ id: "fast" }],
  };
  const historyStarted = deferred<void>();
  const history = deferred<unknown>();
  harness.handler = (method) => {
    if (method === "model/list") return { data: [capable, second, limited], nextCursor: null };
    if (method === "thread/items/list") {
      historyStarted.resolve();
      return history.promise;
    }
    if (method === "thread/subscribe")
      return {
        status: "subscribed",
        subscriptionId: "s",
        thread: { ...header(), extra: { serviceTier: "priority" } },
        checkpoint: { itemsBackwardsCursor: "tail", liveItems: [] },
      };
    if (method === "conversation/settings/update") return { status: "applied" };
  };
  await workspace.refreshHost("mini");
  const loading = workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  await historyStarted.promise;
  harness.emit("thread/settings/updated", {
    threadId: "shared",
    threadSettings: { model: capable.model, effort: "high", serviceTier: "ultrafast" },
  });
  history.resolve({ data: [], nextCursor: null });
  await loading;
  expect(workspace.draft).toMatchObject({ fast: true, serviceTier: "ultrafast" });
  await workspace.chooseReasoning("high");
  expect(
    harness.calls.filter((call) => call.method === "conversation/settings/update").at(-1)?.params.serviceTier,
  ).toBe("ultrafast");
  const other = workspace.choices().find((choice) => choice.id === "second");
  await workspace.chooseModel(other);
  expect(
    harness.calls.filter((call) => call.method === "conversation/settings/update").at(-1)?.params.serviceTier,
  ).toBe("ultrafast");
  const unsupported = workspace.choices().find((choice) => choice.id === "limited");
  await workspace.chooseModel(unsupported);
  expect(
    harness.calls.filter((call) => call.method === "conversation/settings/update").at(-1)?.params.serviceTier,
  ).toBeUndefined();
  await workspace.chooseModel(other);
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  expect(harness.calls.find((call) => call.method === "turn/start")?.params.serviceTier).toBe("ultrafast");
  harness.emit("thread/settings/updated", {
    threadId: "shared",
    threadSettings: { model: "second", effort: "high" },
  });
  expect(workspace.draft.serviceTier).toBe("ultrafast");
  harness.emit("thread/settings/updated", {
    threadId: "shared",
    threadSettings: { model: "second", effort: "high", serviceTier: "priority" },
  });
  expect(workspace.draft).toMatchObject({ fast: true, serviceTier: "priority" });
  harness.emit("thread/settings/updated", {
    threadId: "shared",
    threadSettings: { model: "second", effort: "high", serviceTier: "ultrafast" },
  });
  await workspace.chooseSpeed("standard");
  expect(
    harness.calls.filter((call) => call.method === "conversation/settings/update").at(-1)?.params.serviceTier,
  ).toBeNull();
  expect(workspace.draft.fast).toBe(false);
  expect(workspace.draft.serviceTier).toBeNull();
  await workspace.chooseSpeed("fast");
  expect(
    harness.calls.filter((call) => call.method === "conversation/settings/update").at(-1)?.params.serviceTier,
  ).toBe("fast");
  expect(workspace.preference("codex.fastModeEnabled")).toBe(true);
  harness.emit("thread/settings/updated", {
    threadId: "shared",
    threadSettings: { model: "second", effort: "high", serviceTier: "ultrafast" },
  });
  workspace.selectWorkingDirectory("/different");
  expect(workspace.draft).toMatchObject({ cwd: "/different", serviceTier: "ultrafast" });
  workspace.updateDraft({ text: "Hello again" });
  await workspace.send();
  expect(harness.calls.find((call) => call.method === "thread/start")?.params.serviceTier).toBe("ultrafast");
});

for (const route of [
  { id: "claude_fallback", model: "opus", modelProvider: "claude", provider: "claude" },
  { id: "copilot-fallback", model: "copilot/gpt-6.1-sol", modelProvider: "copilot", provider: "codex" },
  { id: "native-fallback", model: "test-model", modelProvider: "openai", provider: "codex" },
  { id: "native-unchanged", model: "test-model", modelProvider: "openai", provider: "codex" },
] as const) {
  for (const effort of ["", "ultra"]) {
    test(`new admission adopts ${route.id} with ${effort || "Automatic"} for first dispatch and saved draft`, async () => {
      const storage = new MemoryStorage();
      const { workspace, harness } = await setup(["mini"], storage);
      workspace.updateDraft({
        model: route.id === "native-fallback" ? "opus" : "test-model",
        provider: route.id === "native-fallback" ? "claude" : "codex",
        text: "Hello",
        effort,
        fast: true,
      });
      harness.handler = (method) =>
        method === "thread/start"
          ? {
              model: route.model,
              reasoningEffort: "high",
              thread: {
                ...header(route.id),
                model: route.id === "native-fallback" ? null : route.model,
                modelProvider: route.modelProvider,
                reasoningEffort: route.id === "native-fallback" ? null : "high",
                extra: { serviceTier: null },
              },
            }
          : undefined;
      await workspace.send();
      const start = harness.calls.find((call) => call.method === "thread/start")?.params;
      expect(start?.acceptProviderFallback).toBe(true);
      expect(start?.config).toEqual(effort ? { model_reasoning_effort: effort } : undefined);
      const effectiveEffort = route.id === "native-unchanged" && effort === "" ? "" : "high";
      const turn = harness.calls.find((call) => call.method === "turn/start")?.params;
      expect(turn).toMatchObject({
        threadId: route.id,
        model: route.model,
        effort: effectiveEffort || null,
        serviceTier: null,
      });
      expect(workspace.selectedConversation?.header.provider).toBe(route.provider);
      expect(workspace.draft).toMatchObject({
        provider: route.provider,
        model: route.model,
        effort: effectiveEffort,
        fast: route.id === "native-unchanged",
      });
      expect(storage.getItem("remotecoder.web.drafts.v1")).toContain(route.model);
    });
  }
}

test.each([
  {
    field: "provider",
    change: { provider: "claude", model: "opus" },
    kept: { provider: "codex", model: "test-model", text: "Hello" },
  },
  {
    field: "effort and speed",
    change: { effort: "low", fast: true },
    kept: { effort: "low", fast: true, text: "Hello" },
  },
] as const)(
  "a newer $field choice aborts dispatch after the thread is admitted",
  async ({ change, kept }) => {
    const { workspace, harness } = await setup();
    workspace.updateDraft({ model: "test-model", text: "Hello", effort: "high" });
    const pending = deferred<unknown>();
    const started = deferred<void>();
    harness.handler = (method) => {
      if (method !== "thread/start") return undefined;
      started.resolve();
      return pending.promise;
    };
    const sending = workspace.send();
    await started.promise;
    workspace.updateDraft(change);
    pending.resolve({ thread: { ...header("fresh"), modelProvider: "openai" } });
    await expect(sending).rejects.toThrow("changed before sending");
    expect(workspace.draft).toMatchObject(kept);
    expect(harness.calls.some(({ method }) => method === "turn/start")).toBe(false);
  },
);

test("a locally prepared thread gains its first submitted preview without changing it on follow-ups", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) =>
    method === "thread/start" ? { thread: { ...header("fresh"), name: null, preview: "" } } : undefined;
  workspace.updateDraft({ model: "test-model", text: "First submitted message" });
  await workspace.prepareVoiceConversation();
  expect(harness.calls.find((call) => call.method === "thread/start")?.params.serviceName).toBe(
    "RemoteCoder Voice",
  );
  expect(workspace.selectedConversation?.header.preview).toBe("");
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === "fresh")?.preview).toBe("");
  await workspace.send();
  expect(workspace.selectedConversation?.header.preview).toBe("First submitted message");
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === "fresh")?.preview).toBe(
    "First submitted message",
  );
  harness.emit("turn/completed", { threadId: "fresh", turn: { id: "running" } });
  workspace.updateDraft({ text: "Follow-up message" });
  await workspace.send();
  expect(workspace.selectedConversation?.header.preview).toBe("First submitted message");
  harness.emit("thread/name/updated", { threadId: "fresh", threadName: "Generated title" });
  expect(workspace.selectedConversation?.header.name).toBe("Generated title");
  expect(workspace.selectedHost?.threads.find((thread) => thread.id === "fresh")?.name).toBe(
    "Generated title",
  );
});

test("uploaded images and files use the native path handoff on both providers", async () => {
  for (const provider of ["codex", "claude"] as const) {
    for (const fixture of attachedFiles.cases) {
      const { workspace, harness } = await setup();
      const choice = workspace.choices().find((choice) => choice.provider === provider);
      if (!choice) throw new Error("Missing fixture model");
      workspace.updateDraft({
        provider,
        model: choice.id,
        text: fixture.body,
        attachments: fixture.paths.map((path, index) => ({
          id: String(index),
          path,
          name: path.split("/").at(-1) ?? "file",
          type: index === 0 ? "image/png" : "text/plain",
          bytes: 3,
          sha256: "test",
        })),
      });
      await workspace.send();
      expect(harness.calls.find((call) => call.method === "turn/start")?.params.input).toEqual([
        { type: "text", text: fixture.message, text_elements: [] },
      ]);
    }
  }
});

test("two sends before thread setup acknowledges create one conversation and one turn", async () => {
  const { workspace, harness } = await setup();
  workspace.updateDraft({ model: "test-model", text: "First", effort: "high" });
  const start = deferred<unknown>();
  harness.handler = (method) => (method === "thread/start" ? start.promise : undefined);
  const first = workspace.send();
  await expect(workspace.send()).rejects.toThrow("already being submitted");
  harness.emit("thread/started", { thread: header("created") });
  start.resolve({ thread: header("created") });
  await first;
  expect(harness.calls.filter((call) => call.method === "thread/start")).toHaveLength(1);
  expect(harness.calls.filter((call) => call.method === "turn/start")).toHaveLength(1);
  expect(harness.calls.some((call) => call.method === "thread/resume")).toBe(false);
  expect(workspace.selectedHost?.threads.filter((thread) => thread.id === "created")).toHaveLength(1);
  expect(workspace.draft.text).toBe("");
});

test.each([
  { preparation: "thread/start", threadId: "created" },
  { preparation: "thread/resume", threadId: "shared" },
])(
  "editing a dictation during $preparation retains the edit and dispatches nothing",
  async ({ preparation, threadId }) => {
    const { workspace, harness } = await setup(["mini"], new MemoryStorage());
    const pending = deferred<unknown>();
    const started = deferred<void>();
    harness.handler = (method) => {
      if (method === "thread/subscribe") return { status: "unavailable" };
      if (method !== preparation) return undefined;
      started.resolve();
      return pending.promise;
    };
    if (threadId === "shared") await workspace.selectConversation({ hostId: "mini", threadId });
    else workspace.updateDraft({ model: "test-model" });
    workspace.applyDictation(workspace.draftKey, "Prompt A", undefined, {
      hostId: "mini",
      uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
      sha256: "2".repeat(64),
    });
    const sending = workspace.send();
    await started.promise;
    workspace.updateDraft({ text: "Prompt B" });
    pending.resolve({ thread: header(threadId) });
    await expect(sending).rejects.toThrow("changed before sending");
    expect(workspace.draft.text).toBe("Prompt B");
    expect(workspace.draft.dictationClips).toBeUndefined();
    expect(workspace.selectedConversation?.address.threadId).toBe(threadId);
    expect(harness.calls.filter(({ method }) => method === preparation)).toHaveLength(1);
    expect(harness.calls.some(({ method }) => method === "turn/start")).toBe(false);
  },
);

test("a draft edit during write-ahead receipt persistence removes the unsubmitted receipt", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ text: "Original" });
  const write = storage.setItem.bind(storage);
  storage.setItem = (key, value) => {
    write(key, value);
    if (key === "remotecoder.web.submissions.v1" && value !== "[]") {
      storage.setItem = write;
      workspace.updateDraft({ text: "Revised" });
    }
  };
  await expect(workspace.send()).rejects.toThrow("changed before sending");
  expect(workspace.draft.text).toBe("Revised");
  expect(workspace.draft.uncertain).toBeUndefined();
  expect(storage.getItem("remotecoder.web.submissions.v1")).toBe("[]");
  expect(harness.calls.some(({ method }) => method === "turn/start")).toBe(false);
});

test("a delivered prompt stays sent when the connection drops before acknowledgment", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.handler = (method, { threadId, clientUserMessageId, input }) => {
    if (method !== "turn/start") return;
    harness.emit("item/completed", {
      threadId,
      turnId: "t",
      item: { type: "userMessage", id: "prompt", clientId: clientUserMessageId, content: input },
    });
    throw new Error("Connection lost");
  };
  workspace.updateDraft({ text: "Send once" });
  await workspace.send();
  expect(workspace.draft.text).toBe("");
  expect(workspace.selectedConversation?.rows).toHaveLength(1);
});

test("a definitive send rejection replaces the published row and retains its unsent draft", async () => {
  const { workspace, harness } = await setup();
  workspace.updateDraft({ model: "test-model", text: "Keep this draft" });
  let publishedSending: unknown;
  const unsubscribe = workspace.subscribe(() => {
    const row = workspace.selectedConversation?.rows[0];
    if (row?.delivery === "sending") publishedSending = row;
  });
  harness.handler = (method) => {
    if (method === "turn/start") throw new RpcError("Rejected input", -32602);
  };
  await expect(workspace.send()).rejects.toThrow("Rejected input");
  unsubscribe();
  expect(publishedSending).toBeDefined();
  expect(workspace.selectedConversation?.rows[0]).not.toBe(publishedSending);
  expect(workspace.selectedConversation?.rows[0]?.delivery).toBe("failed");
  expect(workspace.draft.text).toBe("Keep this draft");
  expect(workspace.draft.uncertain).toBeUndefined();
});

test("acknowledging prompt A keeps successor draft B typed while A was in flight", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ model: "test-model", text: "A" });
  const turn = deferred<unknown>();
  const dispatched = deferred<void>();
  harness.handler = (method) => {
    if (method !== "turn/start") return undefined;
    dispatched.resolve();
    return turn.promise;
  };
  const sending = workspace.send();
  await dispatched.promise;
  workspace.updateDraft({ text: "B" });
  turn.resolve({ turn: { id: "t" } });
  await sending;
  expect(workspace.draft.text).toBe("B");
});

test("unknown activity cannot start a second turn", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) => (method === "daemon/activeTurns" ? activity(false) : undefined);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ model: "test-model", text: "Unsafe to guess" });
  await expect(workspace.send()).rejects.toThrow("Turn status is unavailable");
  expect(harness.calls.some((call) => call.method === "turn/start")).toBe(false);
});

test("reload during an unacknowledged dispatch restores an uncertain submission receipt", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ model: "test-model", text: "Do not duplicate" });
  const pending = deferred<unknown>();
  const dispatched = deferred<void>();
  harness.handler = (method) => {
    if (method !== "turn/start") return undefined;
    dispatched.resolve();
    return pending.promise;
  };
  const sending = workspace.send();
  await dispatched.promise;
  expect(storage.getItem("remotecoder.web.submissions.v1")).toContain("shared");
  const reloaded = await setup(["mini"], storage);
  await reloaded.workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  expect(reloaded.workspace.draft.uncertain).toBeTruthy();
  await expect(reloaded.workspace.send()).rejects.toThrow("uncertain delivery");
  pending.resolve({ turn: { id: "t" } });
  await sending;
});

test("canonical history reconciles a new-chat receipt after reload without retaining a duplicate draft", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  workspace.updateDraft({ model: "test-model", text: "Accepted before the browser closed" });
  const pending = deferred<unknown>();
  const dispatched = deferred<void>();
  harness.handler = (method) => {
    if (method === "thread/start") return { thread: header("created") };
    if (method !== "turn/start") return undefined;
    dispatched.resolve();
    return pending.promise;
  };
  const sending = workspace.send();
  await dispatched.promise;
  const admitted = harness.calls.find((call) => call.method === "turn/start");
  const clientId = admitted?.params.clientUserMessageId;
  expect(clientId).toBeString();
  const reloaded = await setup(["mini"], storage);
  reloaded.harness.handler = (method) => {
    if (method === "thread/list") return { data: [header("created")], nextCursor: null };
    if (method === "thread/items/list")
      return {
        data: [
          {
            turnId: "t",
            isComplete: true,
            item: {
              type: "userMessage",
              id: "canonical",
              clientId,
              content: [{ type: "text", text: "Accepted before the browser closed" }],
            },
          },
        ],
        nextCursor: null,
      };
  };
  await reloaded.workspace.refreshHost("mini");
  await reloaded.workspace.selectConversation({ hostId: "mini", threadId: "created" });
  expect(reloaded.workspace.draft.uncertain).toBeUndefined();
  expect(reloaded.workspace.draft.text).toBe("");
  pending.resolve({ turn: { id: "t" } });
  await sending;
});

test("an enrolled send stays on its captured binding while navigation preserves another draft", async () => {
  const { workspace, harnesses } = await setupContexts();
  const enrolled = executionTarget("mini", { accountId: enrollmentId, generation: 1 });
  await workspace.selectTarget(enrolled);
  workspace.updateDraft({ model: "test-model", text: "Enrolled prompt" });
  const harness = harnesses.get(targetKey(enrolled));
  if (!harness) throw new Error("The enrolled harness is unavailable");
  const pending = deferred<unknown>();
  const started = deferred<void>();
  harness.handler = (method) => {
    if (method !== "turn/start") return undefined;
    started.resolve();
    return pending.promise;
  };
  const sending = workspace.send();
  await started.promise;
  await workspace.selectTarget({ hostId: "mini" });
  workspace.updateDraft({ text: "Successor on default" });
  pending.resolve({ turn: { id: "enrolled-turn" } });
  await sending;
  expect(workspace.draft.text).toBe("Successor on default");
  expect(harness.calls.filter((call) => call.method === "turn/start")).toHaveLength(1);
  expect(
    harnesses.get(targetKey({ hostId: "mini" }))?.calls.filter((call) => call.method === "turn/start"),
  ).toHaveLength(0);
});

test("fresh voice preparation coalesces admission and preserves the latest draft without sending input", async () => {
  const { workspace, harness } = await setup();
  const pending = deferred<unknown>();
  harness.handler = (method) => (method === "thread/start" ? pending.promise : undefined);
  workspace.newConversation();
  workspace.updateDraft({ model: "test-model", text: "Keep this draft" });
  const key = workspace.draftKey;
  const first = workspace.prepareVoiceConversation();
  const second = workspace.prepareVoiceConversation();
  expect(second).toBe(first);
  expect(workspace.isSubmitting).toBe(true);
  await expect(workspace.send()).rejects.toThrow("already");
  const attachment = {
    id: "file",
    name: "notes.txt",
    bytes: 3,
    type: "text/plain",
    path: "/workspace/notes.txt",
    sha256: "a".repeat(64),
  };
  workspace.updateDraft({ text: "Edited during preparation", attachments: [attachment] });
  pending.resolve({ thread: header("voice-created") });
  const conversation = await first;
  expect(conversation.address).toEqual({ hostId: "mini", threadId: "voice-created" });
  expect(conversation.resumeRequired).toBe(false);
  expect(workspace.selectedConversation).toBe(conversation);
  expect(workspace.draft.text).toBe("Edited during preparation");
  expect(workspace.draft.attachments).toEqual([attachment]);
  expect(workspace.getSnapshot().drafts.has(key)).toBe(false);
  expect(workspace.isSubmitting).toBe(false);
  expect(harness.calls.filter((call) => call.method === "thread/start")).toHaveLength(1);
  expect(
    harness.calls.some((call) => ["thread/resume", "thread/items/list", "turn/start"].includes(call.method)),
  ).toBe(false);
  expect(await workspace.prepareVoiceConversation()).toBe(conversation);
  expect(harness.calls.filter((call) => call.method === "thread/start")).toHaveLength(1);
});

test.each([
  { generation: "kept", retired: false },
  { generation: "retired", retired: true },
])(
  "voice preparation keeps its account and draft when its generation is $generation",
  async ({ retired }) => {
    const { workspace, harnesses, replaceGeneration } = await setupContexts();
    const enrolled = executionTarget("mini", { accountId: enrollmentId, generation: 1 });
    await workspace.selectTarget(enrolled);
    workspace.updateDraft({ model: "test-model", text: "Original enrolled draft" });
    const harness = harnesses.get(targetKey(enrolled));
    if (!harness) throw new Error("The enrolled harness is unavailable");
    const pending = deferred<unknown>();
    const started = deferred<void>();
    harness.handler = (method) => {
      if (method !== "thread/start") return undefined;
      started.resolve();
      return pending.promise;
    };
    const key = workspace.draftKey;
    const preparing = workspace.prepareVoiceConversation();
    await started.promise;
    if (retired) {
      replaceGeneration();
      await workspace.refreshAccounts("mini");
      pending.resolve({ thread: header("voice-enrolled") });
      await expect(preparing).rejects.toThrow();
      expect(workspace.getSnapshot().drafts.get(key)?.text).toBe("Original enrolled draft");
      expect(workspace.getSnapshot().conversations.size).toBe(0);
      expect(workspace.isSubmitting).toBe(false);
      return;
    }
    await workspace.selectTarget({ hostId: "mini" });
    workspace.updateDraft({ text: "Current default draft" });
    pending.resolve({ thread: header("voice-enrolled") });
    const conversation = await preparing;
    expect(conversation.address).toEqual({ ...enrolled, threadId: "voice-enrolled" });
    expect(workspace.selectedConversation).toBeUndefined();
    expect(workspace.draft.text).toBe("Current default draft");
    expect(workspace.getSnapshot().drafts.get(addressKey(conversation.address))?.text).toBe(
      "Original enrolled draft",
    );
    expect(
      harnesses.get(targetKey({ hostId: "mini" }))?.calls.some((call) => call.method === "thread/start"),
    ).toBe(false);
  },
);

test("accepted Claude steers survive switching until the provider echoes their canonical client identity", async () => {
  const { workspace, harness } = await setupClaude();
  const previous = harness.handler;
  const prompt = {
    turnId: "active",
    item: { type: "userMessage", id: "prompt", content: [{ type: "text", text: "Initial prompt" }] },
    isComplete: true,
  };
  let canonical: unknown[] = [prompt];
  harness.handler = (method, params) => {
    if (method === "thread/items/list" && params.threadId === "claude_owned")
      return { data: [...canonical].reverse(), nextCursor: null };
    if (method === "daemon/activeTurns")
      return { ...activity(), activeTurns: [{ threadId: "claude_owned", turnId: "active" }] };
    if (method === "turn/steer") return { turnId: "active" };
    return previous?.(method, params);
  };
  const address = { hostId: "mini", threadId: "claude_owned" };
  await workspace.selectConversation(address);
  const choice = workspace.choices().find((choice) => choice.provider === "claude");
  if (!choice) throw new Error("Missing Claude fixture model");
  workspace.updateDraft({ model: choice.id, text: "Also inspect the second file" });
  await workspace.send();
  const sent = harness.calls.find((call) => call.method === "turn/steer");
  const clientId = String(sent?.params.clientUserMessageId);
  harness.emit("item/completed", {
    threadId: address.threadId,
    turnId: "active",
    item: { type: "agentMessage", id: "after-steer", text: "Still working" },
  });
  canonical = [
    prompt,
    { turnId: "active", item: { type: "agentMessage", id: "after-steer", text: "Still working" } },
  ];
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  await workspace.selectConversation(address);
  expect(workspace.selectedConversation?.rows.map((row) => row.entry.item.id)).toEqual([
    "prompt",
    clientId,
    "after-steer",
  ]);
  expect(workspace.selectedConversation?.rows[1]?.delivery).toBe("admitted");
  expect(workspace.selectedConversation?.rows[1]?.steer).toBe(true);
  canonical = [
    prompt,
    {
      turnId: "active",
      item: { type: "userMessage", id: "provider-steer", clientId, content: sent?.params.input },
    },
    canonical[1],
  ];
  await workspace.loadConversation(address);
  expect(workspace.selectedConversation?.rows.map((row) => row.entry.item.id)).toEqual([
    "prompt",
    "provider-steer",
    "after-steer",
  ]);
  expect(workspace.selectedConversation?.rows[1]?.delivery).toBeUndefined();
  expect(workspace.selectedConversation?.rows[1]?.steer).toBe(false);
});

test("untaken steers survive eviction and reload until a canonical echo reconciles their exact input", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  let firstInput: unknown;
  let firstClientId: string | undefined;
  harness.handler = (method, params) =>
    method === "turn/steer" ? { turnId: params.expectedTurnId } : undefined;
  let firstAddress: Address | undefined;
  for (let index = 0; index < 6; index++) {
    workspace.newConversation();
    workspace.updateDraft({ model: "test-model", text: `Initial ${index}` });
    await workspace.send();
    const conversation = workspace.selectedConversation;
    const original = conversation?.rows[0]?.entry.item;
    if (!conversation || original?.type !== "userMessage") throw new Error("Missing initial input");
    firstAddress ??= conversation.address;
    harness.emit("item/completed", {
      threadId: conversation.address.threadId,
      turnId: "running",
      item: { ...original, id: `canonical-${index}` },
    });
    workspace.updateDraft({
      text: `Untaken steer ${index}`,
      attachments: [
        {
          id: "f",
          name: "plan.txt",
          path: "/workspace/plan.txt",
          bytes: 12,
          type: "text/plain",
          sha256: "test",
        },
      ],
    });
    await workspace.send();
    if (index === 0) {
      const sent = harness.calls.find((call) => call.method === "turn/steer");
      firstInput = sent?.params.input;
      firstClientId = String(sent?.params.clientUserMessageId);
    }
    harness.emit("turn/completed", {
      threadId: conversation.address.threadId,
      turn: { id: "running", status: index % 2 ? "interrupted" : "completed" },
    });
    expect(conversation.rows.at(-1)?.delivery).toBe("uncertain");
    expect(conversation.rows.at(-1)?.steer).toBe(true);
  }
  workspace.newConversation();
  workspace.updateDraft({ model: "test-model", text: "Seventh" });
  await workspace.send();
  if (!firstAddress) throw new Error("Missing first address");
  expect(workspace.getSnapshot().conversations.has(addressKey(firstAddress))).toBe(false);
  expect(workspace.getSnapshot().conversations.size).toBe(6);
  await workspace.selectConversation(firstAddress);
  expect(workspace.selectedConversation?.rows.at(-1)?.entry.item).toMatchObject({ content: firstInput });
  workspace.dispose();
  const reloaded = await setup(["mini"], storage);
  expect(reloaded.workspace.getSnapshot().error).toBeUndefined();
  reloaded.harness.handler = (method, params) =>
    method === "thread/read" ? { thread: header(String(params.threadId)) } : undefined;
  await reloaded.workspace.selectConversation(firstAddress);
  expect(reloaded.workspace.selectedConversation?.rows.at(-1)).toMatchObject({
    steer: true,
    delivery: "uncertain",
    entry: { item: { clientId: firstClientId, content: firstInput } },
  });
  expect(reloaded.harness.calls.some((call) => ["turn/start", "turn/steer"].includes(call.method))).toBe(
    false,
  );
  reloaded.harness.emit("item/completed", {
    threadId: firstAddress.threadId,
    turnId: "after-stop",
    item: { type: "userMessage", id: "echo-after-stop", clientId: firstClientId, content: firstInput },
  });
  expect(reloaded.workspace.selectedConversation?.rows).toHaveLength(1);
  expect(reloaded.workspace.selectedConversation?.rows[0]?.steer).toBe(false);
  expect(storage.getItem("remotecoder.web.submissions.v1")).not.toContain(firstClientId ?? "missing");
});

test("a late start acknowledgment cannot reopen a finished reply", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.handler = (method, { threadId }) => {
    if (method !== "turn/start") return;
    harness.emit("turn/started", { threadId, turn: { id: "quick" } });
    harness.emit("turn/completed", { threadId, turn: { id: "quick", status: "completed" } });
    return { turn: { id: "quick" } };
  };
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  expect(workspace.selectedConversation?.activeTurnId).toBeNull();
});

test("a steer acknowledgement after turn completion cannot resurrect the turn or confirm untaken input", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.emit("turn/started", { threadId: "shared", turn: { id: "active" } });
  const pending = deferred<unknown>();
  const dispatched = deferred<void>();
  harness.handler = (method) => {
    if (method !== "turn/steer") return undefined;
    dispatched.resolve();
    return pending.promise;
  };
  workspace.updateDraft({ model: "test-model", text: "Arrived at the end" });
  const sending = workspace.send();
  await dispatched.promise;
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "active", status: "completed" } });
  pending.resolve({ turnId: "active" });
  await sending;
  expect(workspace.selectedConversation?.activeTurnId).toBeNull();
  expect(workspace.selectedConversation?.rows.at(-1)?.delivery).toBe("uncertain");
  expect(workspace.selectedConversation?.rows.at(-1)?.steer).toBe(true);
});

test("recovery leaves steers pending for unknown activity and unconfirms them once the turn is known to have ended", async () => {
  const { workspace, harness } = await setupClaude();
  const previous = harness.handler;
  let active = true;
  let covered = true;
  const activeTurns = () => ({
    ...activity(),
    coverage: { codex: true, claude: covered },
    activeTurns: active ? [{ threadId: "claude_owned", turnId: "active" }] : [],
  });
  harness.handler = (method, params) => {
    if (method === "daemon/activeTurns") return activeTurns();
    if (method === "turn/steer") {
      active = false;
      covered = false;
      harness.emit("daemon/activeTurnsChanged", activeTurns());
      return { turnId: "active" };
    }
    return previous?.(method, params);
  };
  const address = { hostId: "mini", threadId: "claude_owned" };
  await workspace.selectConversation(address);
  const choice = workspace.choices().find((choice) => choice.provider === "claude");
  if (!choice) throw new Error("Missing Claude model");
  workspace.updateDraft({ model: choice.id, text: "Input without a terminal notification" });
  await workspace.send();
  expect(workspace.selectedConversation?.activeTurnId).toBeUndefined();
  expect(workspace.selectedConversation?.rows.at(-1)?.delivery).toBe("admitted");
  await workspace.loadConversation(address);
  expect(workspace.selectedConversation?.activeTurnId).toBeUndefined();
  expect(workspace.selectedConversation?.rows.at(-1)?.delivery).toBe("admitted");
  covered = true;
  harness.emit("daemon/activeTurnsChanged", activeTurns());
  expect(workspace.selectedConversation?.activeTurnId).toBeNull();
  expect(workspace.selectedConversation?.rows.at(-1)?.delivery).toBe("uncertain");
});

test.each(["send", "queue"] as const)("a canonical echo survives a late %s acknowledgment", async (mode) => {
  const { workspace, harness } = await setupClaude();
  const previous = harness.handler;
  const address = { hostId: "mini", threadId: "claude_owned" };
  harness.handler = (method, params) => {
    if (method === "daemon/activeTurns")
      return { ...activity(), activeTurns: [{ threadId: address.threadId, turnId: "active" }] };
    if (method === (mode === "queue" ? "thread/queue/add" : "turn/steer")) {
      if (mode === "queue")
        harness.emit("turn/completed", {
          threadId: address.threadId,
          turn: { id: "active", status: "completed" },
        });
      harness.emit("item/completed", {
        threadId: address.threadId,
        turnId: mode === "queue" ? "next" : "active",
        item: {
          type: "userMessage",
          id: params.clientUserMessageId,
          clientId: params.clientUserMessageId,
          content: params.input,
        },
      });
      return mode === "queue"
        ? { queuedSubmission: { id: params.clientUserMessageId, ...params } }
        : { turnId: "active" };
    }
    return previous?.(method, params);
  };
  await workspace.selectConversation(address);
  const choice = workspace.choices().find((choice) => choice.provider === "claude");
  if (!choice) throw new Error("Missing Claude fixture model");
  workspace.updateDraft({ model: choice.id, text: "Canonical before acknowledgment" });
  await workspace.send(mode);
  const rows = workspace.selectedConversation?.rows;
  expect(rows).toHaveLength(1);
  expect(rows?.[0]?.delivery).toBeUndefined();
});

test("restoring an unconfirmed steer preserves draft input and attachment identities while freeing exhausted receipts", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  const address = { hostId: "mini", threadId: "shared" };
  await workspace.selectConversation(address);
  harness.handler = (method, params) =>
    method === "turn/steer" ? { turnId: params.expectedTurnId } : undefined;
  const attachment = {
    id: "original-attachment",
    name: "Original.txt",
    path: "/workspace/original.txt",
    bytes: 12,
    type: "text/plain",
    sha256: "original-hash",
  };
  let firstId = "";
  for (let index = 0; index < 64; index++) {
    const turnId = `turn-${index}`;
    harness.emit("turn/started", { threadId: "shared", turn: { id: turnId } });
    workspace.updateDraft({ text: `  Steer ${index}\n`, attachments: [attachment] });
    await workspace.send();
    if (index === 0) {
      firstId = String(harness.calls.at(-1)?.params.clientUserMessageId);
      expect(() => workspace.restoreSteer(address, firstId)).toThrow();
    }
    harness.emit("turn/completed", { threadId: "shared", turn: { id: turnId, status: "interrupted" } });
  }
  const existing = {
    ...attachment,
    id: "existing-attachment",
    name: "Existing.txt",
    path: "/workspace/existing.txt",
  };
  workspace.updateDraft({ text: "Existing draft", attachments: [existing] });
  await expect(workspace.send()).rejects.toThrow("Too many unresolved submission receipts");
  workspace.dispose();
  const reloaded = await setup(["mini"], storage);
  await reloaded.workspace.selectConversation(address);
  const removed: string[] = [];
  reloaded.workspace.setRenderer({
    append() {},
    update() {},
    remove(id) {
      removed.push(id);
    },
    dispose() {},
  });
  const before = reloaded.harness.calls.length;
  reloaded.workspace.restoreSteer({ threadId: address.threadId, hostId: address.hostId }, firstId);
  expect(reloaded.harness.calls).toHaveLength(before);
  expect(reloaded.workspace.draft).toMatchObject({
    text: "Existing draft\n  Steer 0\n",
    attachments: [existing, attachment],
  });
  expect(reloaded.workspace.selectedConversation?.rows.some((row) => row.entry.item.id === firstId)).toBe(
    false,
  );
  expect(removed).toContain(`${JSON.stringify(address)}\u0000${firstId}`);
  expect(JSON.parse(storage.getItem("remotecoder.web.submissions.v1") ?? "[]")).toHaveLength(63);
  expect(() => reloaded.workspace.restoreSteer(address, firstId)).toThrow();
  reloaded.workspace.dispose();
  const again = await setup(["mini"], storage);
  await again.workspace.selectConversation(address);
  expect(again.workspace.draft).toMatchObject({
    text: "Existing draft\n  Steer 0\n",
    attachments: [existing, attachment],
  });
  expect(again.workspace.selectedConversation?.rows.some((row) => row.entry.item.id === firstId)).toBe(false);
  await again.workspace.send();
  expect(again.harness.calls.filter((call) => call.method === "turn/start")).toHaveLength(1);
});

test("acknowledged steer receipts do not pin cleared drafts beyond the draft capacity", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method, params) =>
    method === "turn/steer" ? { turnId: params.expectedTurnId } : undefined;
  let firstAddress: Address | undefined;
  let firstId = "";
  for (let index = 0; index < 35; index++) {
    workspace.newConversation();
    workspace.updateDraft({ text: `Initial ${index}` });
    await workspace.send();
    const conversation = workspace.selectedConversation;
    const prompt = conversation?.rows[0]?.entry.item;
    if (!conversation || prompt?.type !== "userMessage") throw new Error("Missing initial input");
    harness.emit("item/completed", {
      threadId: conversation.address.threadId,
      turnId: "running",
      item: { ...prompt, id: `prompt-${index}` },
    });
    workspace.updateDraft({ text: `Untaken ${index}` });
    await workspace.send();
    if (index === 0) {
      firstAddress = conversation.address;
      firstId = String(harness.calls.at(-1)?.params.clientUserMessageId);
    }
    harness.emit("turn/completed", {
      threadId: conversation.address.threadId,
      turn: { id: "running", status: "interrupted" },
    });
  }
  if (!firstAddress) throw new Error("Missing first conversation");
  expect(workspace.getSnapshot().drafts.size).toBeLessThanOrEqual(32);
  expect(workspace.getSnapshot().drafts.has(addressKey(firstAddress))).toBe(false);
  await workspace.selectConversation(firstAddress);
  workspace.restoreSteer(firstAddress, firstId);
  expect(workspace.draft.text).toBe("Untaken 0");
});

test("loading recovered steers keeps them at their owning turn before later history and live output", async () => {
  for (const placement of ["own-turn", "later-turn", "live-later-turn", "no-later-turn"]) {
    const storage = new MemoryStorage();
    const { workspace, harness } = await setup(["mini"], storage);
    const address = { hostId: "mini", threadId: "shared" };
    await workspace.selectConversation(address);
    harness.handler = (method) => (method === "turn/steer" ? { turnId: "t1" } : undefined);
    harness.emit("turn/started", { threadId: "shared", turn: { id: "t1" } });
    workspace.updateDraft({ text: "Untaken input" });
    await workspace.send();
    const steer = workspace.selectedConversation?.rows.at(-1)?.entry;
    if (!steer || steer.startedAtMs === null) throw new Error("Missing steer");
    harness.emit("turn/completed", { threadId: "shared", turn: { id: "t1", status: "completed" } });
    workspace.dispose();
    const history = [
      {
        turnId: "t0",
        startedAtMs: steer.startedAtMs - 1000,
        item: { type: "agentMessage", id: "older", text: "Older turn" },
      },
      ...(placement === "own-turn"
        ? [
            {
              turnId: "t1",
              startedAtMs: steer.startedAtMs - 100,
              item: { type: "agentMessage", id: "own-first", text: "Own turn" },
            },
            {
              turnId: "t1",
              startedAtMs: steer.startedAtMs + 100,
              item: { type: "agentMessage", id: "own-last", text: "Own tail" },
            },
          ]
        : []),
      ...(placement !== "no-later-turn"
        ? [
            {
              turnId: "t2",
              startedAtMs: null,
              item: { type: "agentMessage", id: "later-first", text: "Next turn" },
            },
            {
              turnId: "t2",
              startedAtMs: steer.startedAtMs + 1000,
              item: { type: "agentMessage", id: "later-last", text: "Next tail" },
            },
          ]
        : []),
    ];
    const reloaded = await setup(["mini"], storage);
    reloaded.harness.handler = (method) => {
      if (method === "thread/items/list") return { data: history.toReversed(), nextCursor: null };
      if (method === "daemon/activeTurns" && placement === "live-later-turn")
        return { ...activity(), activeTurns: [{ threadId: "shared", turnId: "t2" }] };
    };
    await reloaded.workspace.selectConversation(address);
    const expected = [
      "older",
      ...(placement === "own-turn" ? ["own-first", "own-last"] : []),
      steer.item.id,
      ...(placement !== "no-later-turn" ? ["later-first", "later-last"] : []),
    ];
    expect(reloaded.workspace.selectedConversation?.rows.map((row) => row.entry.item.id)).toEqual(expected);
    await reloaded.workspace.loadConversation(address);
    expect(reloaded.workspace.selectedConversation?.rows.map((row) => row.entry.item.id)).toEqual(expected);
    expect(
      reloaded.workspace.selectedConversation?.rows.find((row) => row.entry.item.id === steer.item.id)
        ?.delivery,
    ).toBe("uncertain");
  }
});

test("a full transcript window keeps an older recovered steer available for explicit restoration", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  const address = { hostId: "mini", threadId: "shared" };
  await workspace.selectConversation(address);
  harness.handler = (method) => (method === "turn/steer" ? { turnId: "old-turn" } : undefined);
  harness.emit("turn/started", { threadId: "shared", turn: { id: "old-turn" } });
  workspace.updateDraft({ text: "Do not lose this unconfirmed input" });
  await workspace.send();
  const clientId = String(harness.calls.at(-1)?.params.clientUserMessageId);
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "old-turn", status: "completed" } });
  workspace.dispose();
  const canonical = Array.from({ length: 300 }, (_, index) => ({
    turnId: "new-turn",
    startedAtMs: null,
    item: { type: "agentMessage", id: `later-${index}`, text: `Later output ${index}` },
    isComplete: true,
  }));
  const reloaded = await setup(["mini"], storage);
  reloaded.harness.handler = (method) => {
    if (method === "thread/subscribe")
      return {
        status: "subscribed",
        subscriptionId: "full",
        thread: header(),
        checkpoint: { itemsBackwardsCursor: "tail", liveItems: canonical.slice(100) },
      };
    if (method === "thread/items/list")
      return { data: canonical.slice(0, 100).toReversed(), nextCursor: null };
    if (method === "daemon/activeTurns")
      return { ...activity(), activeTurns: [{ threadId: "shared", turnId: "new-turn" }] };
  };
  await reloaded.workspace.selectConversation(address);
  expect(reloaded.workspace.selectedConversation?.rows.length).toBeLessThanOrEqual(240);
  expect(reloaded.workspace.selectedConversation?.rows.at(-1)?.entry.item.id).toBe("later-299");
  expect(reloaded.workspace.selectedConversation?.rows[0]?.entry.item.id).toBe(clientId);
  reloaded.workspace.restoreSteer(address, clientId);
  expect(reloaded.workspace.draft.text).toBe("Do not lose this unconfirmed input");
});

test.each([true, false])(
  "preserves edited dictation, Unicode and pastes with audio support %s",
  async (supported) => {
    const storage = new MemoryStorage();
    const { workspace, harness } = await setup(["mini"], storage);
    harness.handler = (method) =>
      method === "model/list"
        ? { data: [{ ...model, dictationInput: "direct" }], nextCursor: null }
        : undefined;
    workspace.setPreference("transcription.sendAudio", true);
    harness.emit("daemon/ready", { capabilities: supported ? { dictationAudioV1: true } : {} });
    await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
    await workspace.refreshModelCatalog();
    const first = {
      hostId: "mini",
      uploadId: "9ba7c22e-ceac-46a9-820f-278926020ba1",
      sha256: "1".repeat(64),
    };
    const last = { hostId: "mini", uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c", sha256: "2".repeat(64) };
    const paste = { id: "c4474452-c096-4ac4-a08d-3c4043175450", token: 1, text: "let x = 1;" };
    workspace.updateDraft({ text: "👋 [Pasted text #1]", pastes: [paste] });
    workspace.applyDictation(workspace.draftKey, "First pass", undefined, first);
    workspace.applyDictation(workspace.draftKey, "Kör nästa", undefined, last);
    const start = workspace.draft.text.indexOf("pass");
    workspace.updateDraft({ text: workspace.draft.text.replace("pass", "edit") }, workspace.draftKey, {
      start,
      end: start + 4,
    });
    workspace.updateDraft({ text: `${workspace.draft.text}!` }, workspace.draftKey, {
      start: workspace.draft.text.length,
      end: workspace.draft.text.length,
    });
    expect(workspace.draft.dictationClips).toEqual([{ ...last, location: 16, length: 9 }]);
    await workspace.send();
    const request = harness.calls.find(({ method }) => method === "turn/start");
    const prefix =
      '👋 <remotecoder_pasted_text_v2 id="C4474452-C096-4AC4-A08D-3C4043175450" bytes="10">\nlet x = 1;\n</remotecoder_pasted_text_v2>\nFirst edit\n';
    expect(request?.params.input).toEqual(
      supported
        ? [
            { type: "text", text: prefix, text_elements: [] },
            { type: "rcDictation", text: "Kör nästa", uploadId: last.uploadId, sha256: last.sha256 },
            { type: "text", text: "!", text_elements: [] },
          ]
        : [{ type: "text", text: `${prefix}Kör nästa!`, text_elements: [] }],
    );
  },
);

test.each(["direct", "file"])(
  "Only Mine keeps the original recording for direct audio on %s",
  async (mode) => {
    const { workspace, harness } = await setup(["mini"], new MemoryStorage());
    harness.handler = (method) =>
      method === "model/list" ? { data: [{ ...model, dictationInput: mode }], nextCursor: null } : undefined;
    harness.emit("daemon/ready", { capabilities: { dictationAudioV1: true } });
    await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
    await workspace.refreshModelCatalog();
    workspace.setPreference("transcription.sendAudio", true);
    const audio = { uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c", sha256: "2".repeat(64) };
    workspace.applyDictation(workspace.draftKey, "Mine", "Mine and theirs", {
      ...audio,
      hostId: "mini",
      directOnly: true,
    });
    expect(workspace.draft.dictationRestores?.[0]?.everyone).toBe("Mine and theirs");
    await workspace.send();
    expect(workspace.selectedConversation?.rows.at(-1)?.dictationFallbacks).toBeUndefined();
    const request = harness.calls.find(({ method }) => method === "turn/start");
    expect(request?.params.input).toEqual(
      mode === "direct"
        ? [{ type: "rcDictation", text: "Mine", ...audio }]
        : [{ type: "text", text: "Mine", text_elements: [] }],
    );
  },
);

test.each(["direct", "file"])(
  "dictation defaults to text and disabling audio protects an existing %s draft",
  async (mode) => {
    const { workspace, harness } = await setup(["mini"], new MemoryStorage());
    harness.handler = (method) =>
      method === "model/list" ? { data: [{ ...model, dictationInput: mode }], nextCursor: null } : undefined;
    harness.emit("daemon/ready", { capabilities: { dictationAudioV1: true } });
    await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
    await workspace.refreshModelCatalog();
    const target = workspace.selectedHost?.target;
    expect(workspace.supportsDictationAudio(target)).toBe(false);
    workspace.setPreference("transcription.sendAudio", true);
    expect(workspace.supportsDictationAudio(target)).toBe(true);
    workspace.applyDictation(workspace.draftKey, "My transcript", undefined, {
      hostId: "mini",
      uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
      sha256: "2".repeat(64),
    });
    workspace.setPreference("transcription.sendAudio", false);
    await workspace.send();
    expect(harness.calls.find(({ method }) => method === "turn/start")?.params.input).toEqual([
      { type: "text", text: "My transcript", text_elements: [] },
    ]);
  },
);

test("a recording without words stays in the draft when the route cannot take audio", async () => {
  const { workspace, harness } = await setup(["mini"], new MemoryStorage());
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.applyDictation(workspace.draftKey, "[Audio recording — no transcript]", undefined, {
    hostId: "mini",
    uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
    sha256: "2".repeat(64),
  });
  await expect(workspace.send()).rejects.toThrow("No transcript is available");
  expect(workspace.draft.dictationClips).toHaveLength(1);
  expect(harness.calls.some(({ method }) => method === "turn/start")).toBe(false);
});

test("an identical replacement invalidates the touched clip permanently", async () => {
  const { workspace } = await setup(["mini"], new MemoryStorage());
  workspace.updateDraft({ text: "Leading" });
  const audio = { hostId: "mini", uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c", sha256: "2".repeat(64) };
  workspace.applyDictation(workspace.draftKey, "same", undefined, audio);
  const draft = workspace.draft;
  workspace.updateDraft({ text: draft.text }, workspace.draftKey, { start: 9, end: 10 });
  expect(workspace.draft.dictationClips).toBeUndefined();
  expect(workspace.draft.text).toBe(draft.text);
});

test("delivery numbers include clips that fell back before admission", () => {
  const local = { ordinal: 0, mode: "text" as const, reason: "Recording unavailable" };
  expect(
    displayDeliveries(
      [
        { ordinal: 0, mode: "file" },
        { ordinal: 1, mode: "text", reason: "uploadUnavailable" },
      ],
      [local],
    ),
  ).toEqual([
    local,
    { ordinal: 1, mode: "file" },
    { ordinal: 2, mode: "text", reason: "The recording is no longer available." },
  ]);
});

test("queue change uncertainty keeps the receipt when the submission cannot be confirmed", async () => {
  const storage = new MemoryStorage();
  const { workspace, harness } = await setup(["mini"], storage);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ text: "Keep one copy" });
  harness.handler = (method) => {
    if (method === "thread/queue/add")
      throw new RpcError("Queue acknowledgment lost", -32000, { kind: "queueChangeUncertain" });
  };
  await expect(workspace.send("queue")).rejects.toThrow("Queue acknowledgment lost");
  expect(workspace.draft.uncertain).toBeTruthy();
  expect(storage.getItem("remotecoder.web.submissions.v1")).toContain("Keep one copy");
  expect(harness.calls.filter(({ method }) => method === "thread/queue/add")).toHaveLength(1);
});

test("a confirmed queue entry replaces the local prompt after a lost response", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  let queued: unknown;
  harness.handler = (method, params) => {
    if (method === "thread/queue/add") {
      queued = { id: "q", ...params };
      throw new Error("Connection lost");
    }
    if (method === "thread/queue/list") return { data: [queued] };
  };
  workspace.updateDraft({ text: "Send once" });
  await workspace.send("queue");
  expect(workspace.selectedConversation?.queue).toMatchObject({ value: { entries: [{ id: "q" }] } });
  expect(workspace.selectedConversation?.rows).toHaveLength(0);
});

test("an uncertain override send never marks or clears the composer draft", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  harness.handler = (method) =>
    method === "turn/start" ? Promise.reject(new Error("socket closed")) : undefined;
  workspace.updateDraft({ model: "test-model", text: "Still composing" });
  await expect(workspace.send("send", "Answer to the question")).rejects.toThrow("socket closed");
  expect(workspace.draft.uncertain).toBeUndefined();
  const clientId = harness.calls.find((call) => call.method === "turn/start")?.params.clientUserMessageId;
  harness.emit("item/completed", {
    threadId: "shared",
    turnId: "answered",
    item: {
      type: "userMessage",
      id: "u",
      clientId,
      content: [{ type: "text", text: "Answer to the question" }],
    },
  });
  expect(workspace.draft.text).toBe("Still composing");
  expect(workspace.draft.uncertain).toBeUndefined();
});

test("switching conversations while pins resolve the visual capability sends nothing", async () => {
  const { workspace, harness } = await setup();
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const pin: VisualPin = {
    title: "Plan",
    version: "c".repeat(64),
    label: "Total",
    selector: "#total",
  };
  const gate = deferred<void>();
  const previous = harness.handler;
  harness.handler = (method, params) =>
    method === "host/info"
      ? gate.promise.then(() => ({ homeDirectory: "/home/fixture", visualState: true }))
      : previous?.(method, params);
  workspace.updateDraft({ model: "test-model", text: "Look", visualPins: [pin] });
  const sending = workspace.send();
  workspace.newConversation();
  gate.resolve();
  await expect(sending).rejects.toThrow("The conversation changed before sending");
  expect(harness.calls.map((call) => call.method)).not.toContain("turn/start");
});
