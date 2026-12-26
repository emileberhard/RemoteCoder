import { newerPreference, type PreferenceEntry, preferenceEntry } from "../src/preferences";
import { type Frame, object, string } from "../src/protocol/boundary";
import claudeCatalog from "../src/protocol/claude-models.json";
import {
  applyMarkChange,
  type ConversationMarks,
  decodeMarkChange,
} from "../src/workspace/conversation-marks";
import type { PublicHost } from "./config";

export const fixtureHosts: PublicHost[] = [
  {
    id: "fixture-mini",
    name: "Mac mini · fixture",
    url: "http://127.0.0.1",
    cwd: "/Users/developer/RemoteCoder",
    credentialStatus: "ready",
  },
  {
    id: "fixture-macbook",
    name: "MacBook Pro · fixture",
    url: "http://127.0.0.1",
    cwd: "/Users/developer/Projects",
    credentialStatus: "ready",
  },
];
const emitters = new Map<string, Set<(frame: unknown) => void>>();
const databases = new Map<string, Map<string, Record<string, unknown>>>();
const preferences = new Map<string, Map<string, PreferenceEntry>>();
const marksByHost = new Map<string, ConversationMarks>();
const metadataByHost = new Map<string, { revision: number; entries: Map<string, Record<string, unknown>> }>();
const fixturePatch =
  "diff --git a/example.ts b/example.ts\n--- a/example.ts\n+++ b/example.ts\n@@ -1,2 +1,2 @@\n-const identity = threadId;\n+const identity = { hostId, threadId };\n export { identity };\n";
const epoch = "fixture-epoch-20261013";
type FixtureSelection = {
  provider: string;
  model: string;
  effort: string | null;
  serviceTier: string | null;
  summary: string | null;
};
const switchedActions = ["switch", "start", "steer", "interrupt", "queue", "rename", "changes"];
const originSelection = (value: Record<string, unknown>): FixtureSelection => ({
  provider: value.modelProvider === "claude" ? "claude" : "codex",
  model: String(value.model),
  effort: typeof value.reasoningEffort === "string" ? value.reasoningEffort : null,
  serviceTier: object(value.extra ?? {}).fastModeSelection === true ? "fast" : null,
  summary: null,
});
function switchHeader(value: Record<string, unknown>) {
  const selection = (value.selection as FixtureSelection | undefined) ?? originSelection(value);
  const switched = value.switched === true;
  return {
    threadId: value.id,
    cwd: value.cwd,
    revision: Number(value.switchRevision ?? 0),
    selection,
    observationMode: switched || value.modelProvider === "claude" ? "gateway" : "native",
    switched,
    actions: switched ? switchedActions : [...switchedActions, "fork", "compact", "voice"],
    active: value.activeTurnId
      ? { turnId: value.activeTurnId, provider: selection.provider, model: selection.model }
      : null,
    switchDisabledReason: null,
  };
}
const agent = (id: string, text: string, phase = "final_answer") => ({
  type: "agentMessage",
  id,
  text,
  phase,
  delivery: null,
  questions: null,
});
const user = (id: string, text: string, clientId: string | null = null) => ({
  type: "userMessage",
  id,
  clientId,
  content: [{ type: "text", text, text_elements: [] }],
});
const initialItems = [
  user(
    "user-1",
    "Make the conversation feel calm while the agent is working. Keep the transcript readable and the controls close at hand.\n\nAttached files (uploaded to this host; use these absolute paths):\n- /fixture/vision.svg\n- /fixture/example.txt\n- /fixture/preview.pdf",
  ),
  {
    type: "reasoning",
    id: "reasoning-1",
    summary: ["Checking the transcript ownership and publication cadence."],
    content: [],
  },
  {
    type: "commandExecution",
    id: "command-1",
    command: "rg streamingPublicationInterval Core/Sources",
    cwd: "/Users/developer/RemoteCoder",
    status: "completed",
    commandActions: [],
    aggregatedOutput: "ConversationSession.swift: streamingPublicationInterval = .milliseconds(80)\n",
    exitCode: 0,
    durationMs: 14,
  },
  agent(
    "agent-1",
    "The transcript already has a clear owner. I kept settled rows stable, let the active message update at the existing cadence, and brought the composer closer to the reading surface.\n\n### A quieter conversation\n\n- **Stable history** while new text arrives\n- A single place for model, reasoning and Fast\n- Questions stay visible until you answer or dismiss them\n\n```typescript\nconst address = { hostId, threadId };\nconst conversation = sessions.get(addressKey(address));\n\nif (conversation.activeTurnId) {\n  await gateway.interrupt(address, conversation.activeTurnId);\n}\n```\n\nThe same conversation ID on another host remains a separate conversation.",
  ),
  agent(
    "diagram-1",
    "```mermaid\nflowchart LR\n  accTitle: Exact conversation ownership\n  Browser --> Bridge\n  Bridge --> Mini[Mac mini]\n  Bridge --> Book[MacBook Pro]\n  Mini --> MiniThread[Host and thread]\n  Book --> BookThread[Host and thread]\n```",
  ),
  {
    type: "fileChange",
    id: "files-1",
    status: "completed",
    changes: [
      {
        path: "web-client/src/workspace.ts",
        kind: { type: "update", movePath: null },
        diff: "@@ -1,3 +1,4 @@\n-const key = threadId;\n+const key = addressKey({ hostId, threadId });\n+const publicationInterval = 80;\n",
      },
    ],
  },
  {
    ...agent("question-1", "Which appearance feels best for the browser?"),
    delivery: "async",
    questions: [
      {
        title: "Which appearance feels best for the browser?",
        options: ["Paper (Recommended)", "Midnight Ocean"],
      },
    ],
  },
  agent(
    "artifacts",
    "Local artifacts: [Source](file:///fixture/example.txt#L1)\n\n[![Markdown screenshot](file:///fixture/vision.svg)](file:///fixture/vision.svg)",
  ),
  {
    type: "subAgentActivity",
    id: "child-activity",
    kind: "completed",
    agentThreadId: "fixture-thread-1",
    agentPath: "Check identity",
    model: "gpt-6.1-sol",
    reasoningEffort: "high",
  },
  {
    type: "imageView",
    id: "viewed-image-1",
    path: "/fixture/vision.svg",
    rcMedia: [{ path: "/fixture/vision.svg", mimeType: "image/svg+xml", name: "Viewed image" }],
  },
  {
    type: "mcpToolCall",
    id: "mcp-image-1",
    server: "computer",
    tool: "screenshot",
    status: "completed",
    arguments: {},
    result: {
      content: [{ type: "text", text: "Screenshot captured" }],
      structuredContent: null,
      _meta: null,
    },
    error: null,
    rcMedia: [{ path: "/fixture/vision.svg", mimeType: "image/svg+xml", name: "Computer screenshot" }],
  },
  {
    type: "dynamicToolCall",
    id: "dynamic-image-1",
    tool: "inspect",
    namespace: "tools",
    status: "completed",
    arguments: {},
    success: true,
    contentItems: [{ type: "inputImage", imageUrl: "" }],
    rcMedia: [{ path: "/fixture/vision.svg", mimeType: "image/svg+xml", name: "Tool image" }],
  },
];
type FixtureEdit = [path: string, kind: "added" | "edited" | "deleted", additions: number, deletions: number];
const composerPatch = `diff --git a/RemoteCoder/UI/Chat/Composer/ChatComposerView.swift b/RemoteCoder/UI/Chat/Composer/ChatComposerView.swift
--- a/RemoteCoder/UI/Chat/Composer/ChatComposerView.swift
+++ b/RemoteCoder/UI/Chat/Composer/ChatComposerView.swift
@@ -318,3 +318,5 @@ struct ChatComposerView: View {
 .onChange(of: screen.input) { _, text in
-    screen.draftCache.store(text)
-    screen.draftCache.flushIfIdle()
+    Task { await screen.drafts.save(text) }
+}
+.overlay(alignment: .topTrailing) {
+    DraftSyncBadge(state: screen.draftSyncState)
`;
const fixtureTurns: Record<string, { prompt: string; reply: string; files: FixtureEdit[] }> = {
  "fixture-turn-large": {
    prompt:
      "Drafts get lost when the phone goes offline mid-send. Make them survive offline and sync when the connection comes back, on iPhone, Mac and web.",
    reply:
      "Drafts now save locally on every keystroke and sync through the gateway when the connection returns. If two devices edited the same draft, the newer edit wins and the older one stays recoverable.\n\n- `DraftStore` owns local persistence; `DraftSyncQueue` sends pending drafts on reconnect.\n- The gateway gains `drafts/sync` with revision checks, and the web client uses the same rule.\n- The old defaults-based draft cache is gone. Tests cover relaunch, ordering and conflicts on all three sides.",
    files: [
      ["Core/Sources/RemoteCoderCore/Drafts/DraftStore.swift", "added", 28, 0],
      ["Core/Sources/RemoteCoderCore/Drafts/DraftSyncQueue.swift", "added", 25, 0],
      ["Core/Sources/RemoteCoderCore/Drafts/DraftConflict.swift", "added", 7, 0],
      ["Core/Sources/RemoteCoderCore/Gateway/GatewayClient.swift", "edited", 9, 0],
      ["Core/Sources/RemoteCoderCore/Gateway/GatewayMethods.swift", "edited", 3, 1],
      ["Core/Tests/RemoteCoderCoreTests/Drafts/DraftStoreTests.swift", "added", 17, 0],
      ["Core/Tests/RemoteCoderCoreTests/Drafts/DraftConflictTests.swift", "added", 8, 0],
      ["RemoteCoder/UI/Chat/Composer/ChatComposerView.swift", "edited", 4, 2],
      ["RemoteCoder/UI/Chat/Composer/ComposerDocument.swift", "edited", 4, 0],
      ["RemoteCoder/UI/Chat/Composer/DraftSyncBadge.swift", "added", 14, 0],
      ["RemoteCoder/UI/Chat/Composer/LegacyDraftCache.swift", "deleted", 0, 14],
      ["RemoteCoder/Chat/ChatScreenModel.swift", "edited", 4, 1],
      ["host-daemon-rs/src/drafts/mod.rs", "added", 11, 0],
      ["host-daemon-rs/src/drafts/sync.rs", "added", 13, 0],
      ["host-daemon-rs/src/rpc/methods.rs", "edited", 2, 0],
      ["host-daemon-rs/tests/drafts_sync.rs", "added", 8, 0],
      ["web-client/src/drafts/draftStore.ts", "added", 13, 0],
      ["web-client/src/composer/Composer.tsx", "edited", 3, 1],
      ["web-client/src/drafts/draftStore.test.ts", "added", 7, 0],
      ["docs/system-architecture.md", "edited", 4, 1],
    ],
  },
  "fixture-turn-small": {
    prompt: "The composer looks a bit tall when it’s folded. Tighten it.",
    reply: "The folded composer is now 36 points tall, and its corner radius follows.",
    files: [
      ["RemoteCoder/UI/Chat/Composer/ChatComposerView.swift", "edited", 1, 1],
      ["RemoteCoder/UI/Chat/Composer/ComposerMetrics.swift", "edited", 2, 1],
    ],
  },
};
function editPatch(turnId: string, [path, kind, additions, deletions]: FixtureEdit) {
  if (turnId === "fixture-turn-large" && path.endsWith("/ChatComposerView.swift")) return composerPatch;
  const mode = { added: "new file mode 100644\n", deleted: "deleted file mode 100644\n", edited: "" }[kind];
  const lines = (marker: string, count: number) =>
    Array.from({ length: count }, (_, index) => `${marker}line ${index + 1}\n`).join("");
  return `diff --git a/${path} b/${path}\n${mode}--- ${kind === "added" ? "/dev/null" : `a/${path}`}\n+++ ${kind === "deleted" ? "/dev/null" : `b/${path}`}\n@@ -${kind === "added" ? "0,0" : `1,${deletions}`} +${kind === "deleted" ? "0,0" : `1,${additions}`} @@\n${lines("-", deletions)}${lines("+", additions)}`;
}
const editEntries = (root: string | undefined) =>
  Object.entries(fixtureTurns).flatMap(([turnId, { prompt, reply, files }], turn) =>
    [user(`${turnId}-prompt`, prompt), agent(`${turnId}-reply`, reply)].map((item, index) => ({
      turnId,
      item,
      isComplete: true,
      startedAtOrdinal: turn * 2 + index,
      startedAtMs: 1791890000000 + turn * 600_000 + index * 1000,
      completedAtMs: 1791890000100 + turn * 600_000 + index * 1000,
      ...(index
        ? {
            rcTurnEdits: {
              turnId,
              revision: 1,
              complete: true,
              checkouts: [root],
              files: files.map(([path, kind, additions, deletions]) => ({
                path,
                checkout: 0,
                kind,
                lines: { additions, deletions },
                hasPatch: true,
              })),
              unlistedFiles: 0,
            },
          }
        : {}),
    })),
  );
function database(hostId: string) {
  const existing = databases.get(hostId);
  if (existing) return existing;
  const records = new Map<string, Record<string, unknown>>();
  for (const [index, name] of [
    "A calmer conversation",
    "Keep host identity exact",
    "Review the file changes",
    "Make room for the composer",
    "Long conversation history",
  ].entries()) {
    const claude = index === 3;
    const switched = index === 1;
    const id = index === 0 ? "shared-thread-id" : `${claude ? "claude_" : ""}fixture-thread-${index}`;
    const thread = {
      id,
      name,
      preview:
        index === 0
          ? "A quieter transcript, stable history and a glass composer."
          : "Review the next small improvement.",
      cwd: fixtureHosts.find((host) => host.id === hostId)?.cwd,
      modelProvider: claude ? "claude" : "openai",
      model: claude ? claudeCatalog[0]?.id : "gpt-6.1-sol",
      reasoningEffort: "high",
      updatedAt: 1791891000 - index * 3600,
      createdAt: 1791800000,
      status: { type: "idle" },
      canAcceptDirectInput: true,
      extra: { fastModeSelection: false },
      turns: [],
      entries:
        index === 4
          ? Array.from({ length: 600 }, (_, ordinal) => ({
              turnId: "fixture-long-turn",
              item: agent(
                `history-${ordinal}`,
                `History message ${ordinal}. This paragraph stays in chronological order while reading earlier or newer messages.`,
              ),
              isComplete: true,
              startedAtOrdinal: ordinal,
              startedAtMs: 1791890000000 + ordinal * 1000,
              completedAtMs: 1791890000100 + ordinal * 1000,
            }))
          : index === 0
            ? initialItems.map((item, ordinal) => ({
                turnId: "fixture-turn-1",
                item,
                isComplete: true,
                startedAtOrdinal: ordinal,
                startedAtMs: 1791890000000 + ordinal * 1000,
                completedAtMs: 1791890000100 + ordinal * 1000,
              }))
            : index === 2
              ? editEntries(fixtureHosts.find((host) => host.id === hostId)?.cwd)
              : [
                  {
                    turnId: "fixture-turn-1",
                    item: agent(
                      "intro-1",
                      `This is a synthetic conversation on **${hostId === "fixture-mini" ? "Mac mini" : "MacBook Pro"}**. Try sending a message, queuing a follow-up, switching hosts, or opening Command.`,
                    ),
                    isComplete: true,
                  },
                ],
      queue: [],
      activeTurnId: index === 4 ? "fixture-long-turn" : null,
      questionPending: index === 0,
      questionRevision: 1,
      inputs: new Map<string, Record<string, unknown>>(),
      ...(switched
        ? {
            switched: true,
            switchRevision: 2,
            selection: {
              provider: "claude",
              model: String(claudeCatalog[0]?.id),
              effort: "high",
              serviceTier: null,
              summary: null,
            },
          }
        : {}),
    };
    records.set(id, thread);
  }
  databases.set(hostId, records);
  return records;
}
const catalog = [
  {
    id: "gpt-6.1-sol",
    model: "gpt-6.1-sol",
    displayName: "GPT-6.1 Sol",
    description: "Coding and everyday work",
    hidden: false,
    isDefault: true,
    supportedReasoningEfforts: ["low", "medium", "high", "xhigh"].map((reasoningEffort) => ({
      reasoningEffort,
      description: reasoningEffort,
    })),
    defaultReasoningEffort: "high",
    inputModalities: ["text", "image"],
    serviceTiers: [{ id: "fast", name: "Fast", description: "Priority processing" }],
    additionalSpeedTiers: ["fast"],
  },
  {
    id: "gpt-6-astra",
    model: "gpt-6-astra",
    displayName: "GPT-6 Astra",
    description: "Demanding work",
    hidden: false,
    supportedReasoningEfforts: ["low", "medium", "high", "xhigh"].map((reasoningEffort) => ({
      reasoningEffort,
    })),
    defaultReasoningEffort: "medium",
    inputModalities: ["text", "image"],
    serviceTiers: [],
    additionalSpeedTiers: [],
  },
];

export class FixtureConnection {
  private readonly timers = new Set<ReturnType<typeof setTimeout>>();
  private closed = false;
  constructor(
    private readonly hostId: string,
    private readonly emit: (frame: unknown) => void,
  ) {
    database(hostId);
    const set = emitters.get(hostId) ?? new Set();
    set.add(emit);
    emitters.set(hostId, set);
    emit({
      method: "daemon/ready",
      params: {
        notificationEpoch: epoch,
        notificationSequence: 0,
        capabilities: { conversationSwitching: true },
      },
    });
  }
  private broadcast(method: string, params: unknown) {
    for (const emit of emitters.get(this.hostId) ?? []) emit({ method, params });
  }
  private later(delay: number, callback: () => void) {
    const timer = setTimeout(() => {
      this.timers.delete(timer);
      if (!this.closed) callback();
    }, delay);
    this.timers.add(timer);
  }
  receive(raw: string) {
    let frame: Frame;
    try {
      frame = JSON.parse(raw);
      if (!frame.method || frame.id === undefined) return;
      const result = this.dispatch(frame.method, object(frame.params ?? {}));
      this.emit({ id: frame.id, result });
    } catch (error) {
      const value = JSON.parse(raw);
      this.emit({
        id: value.id,
        error: { code: -32602, message: error instanceof Error ? error.message : "Fixture request failed" },
      });
    }
  }
  private dispatch(method: string, params: Record<string, unknown>): unknown {
    const records = database(this.hostId);
    const threadId = typeof params.threadId === "string" ? params.threadId : undefined;
    const thread = threadId ? records.get(threadId) : undefined;
    const requireThread = () => {
      if (!thread) throw new Error("Unknown exact fixture conversation");
      return thread;
    };
    const headers = () =>
      [...records.values()].map(
        ({
          entries,
          queue,
          activeTurnId,
          questionPending,
          questionRevision,
          inputs,
          switched,
          switchRevision,
          selection,
          settingsRequest,
          ...header
        }) =>
          switched
            ? {
                ...header,
                rcConversation: switchHeader({
                  ...header,
                  switched,
                  switchRevision,
                  selection,
                  activeTurnId,
                }),
              }
            : header,
      );
    if (["initialize", "device/tools/declare", "thread/subscription/close"].includes(method)) return {};
    if (method === "conversation/subscriptions/set") {
      const cursors = Array.isArray(params.cursors) ? params.cursors.map(object) : [];
      return {
        subscriptions: (Array.isArray(params.threadIds) ? params.threadIds : []).map((id) => ({
          threadId: id,
          epoch,
          watermark: 0,
          resyncRequired: cursors.some((cursor) => cursor.threadId === id),
        })),
      };
    }
    if (method === "daemon/replayNotifications")
      return {
        generatedAtUnixSeconds: Date.now() / 1000,
        epoch,
        throughSequence: 0,
        hasMore: false,
        evictedBefore: true,
        gapBefore: true,
        skipped: [],
        oldestSequence: null,
        latestSequence: 0,
        notifications: [],
      };
    if (method === "conversation/resolve") return switchHeader(requireThread());
    if (method === "conversation/input/read") {
      const receipt = (requireThread().inputs as Map<string, Record<string, unknown>>).get(
        String(params.inputId),
      );
      return (
        receipt ?? { threadId, inputId: params.inputId, disposition: "missing", turnId: null, reason: null }
      );
    }
    if (method === "conversation/input/submit") {
      const value = requireThread();
      const inputs = value.inputs as Map<string, Record<string, unknown>>;
      const inputId = String(params.inputId);
      const existing = inputs.get(inputId);
      if (existing) return existing;
      const steer = params.ifActive === "steer";
      const receipt: Record<string, unknown> = { threadId, inputId, turnId: null, reason: null };
      if (!steer && value.activeTurnId) {
        receipt.disposition = "wait";
        receipt.reason = "The chat is working. Send again when it finishes.";
      } else if (!steer && params.expectedRevision !== switchHeader(value).revision) {
        receipt.disposition = "conflict";
        receipt.reason = "This chat’s model changed. Check it and send again.";
      } else {
        const started = object(
          this.dispatch(steer ? "turn/steer" : "turn/start", {
            threadId,
            input: params.input,
            clientUserMessageId: inputId,
            ...(steer ? { expectedTurnId: params.expectedTurnId } : {}),
          }),
        );
        receipt.disposition = steer ? "delivered" : "accepted";
        receipt.turnId = steer ? started.turnId : object(started.turn).id;
      }
      inputs.set(inputId, receipt);
      return receipt;
    }
    if (method === "conversation/agents/classify")
      return { relations: {}, knownRoots: params.threadIds, warnings: [] };
    if (method === "conversation/projects/resolve")
      return {
        projects: (params.directories as string[]).map((cwd) => ({
          cwd,
          root: cwd,
          key: cwd,
          name: cwd.split("/").at(-1),
          kind: "directory",
        })),
      };
    if (method === "conversation/marks/read" || method === "conversation/marks/update") {
      let marks = marksByHost.get(this.hostId) ?? {
        schemaVersion: 4,
        defaultChangesView: { kind: "lastTurn" as const },
        revision: 0,
        readBaseline: 0,
        threads: {},
      };
      if (method === "conversation/marks/update") {
        for (const value of params.changes as unknown[])
          marks = applyMarkChange(marks, decodeMarkChange(value));
        const revision = marks.revision + 1;
        marks = {
          ...marks,
          revision,
          threads: Object.fromEntries(
            Object.entries(marks.threads).map(([id, value]) => [id, { ...value, revision }]),
          ),
        };
      }
      marksByHost.set(this.hostId, marks);
      return method === "conversation/marks/update" ? { delta: marks } : marks;
    }
    if (method === "conversation/metadata/read" || method === "conversation/metadata/update") {
      const metadata = metadataByHost.get(this.hostId) ?? { revision: 0, entries: new Map() };
      metadataByHost.set(this.hostId, metadata);
      if (method === "conversation/metadata/read")
        return params.knownRevision === String(metadata.revision)
          ? { unchanged: true, revision: String(metadata.revision) }
          : { entries: [...metadata.entries.values()], revision: String(metadata.revision) };
      const selection = params.selection as Record<string, unknown>;
      metadata.revision += 1;
      const record = { ...selection, updatedAt: Date.now() / 1000, serverRevision: metadata.revision };
      metadata.entries.set(String(selection.sessionID), record);
      return record;
    }
    if (["changes/read", "changes/summary", "changes/turn"].includes(method)) {
      const root = String(params.directory ?? requireThread().cwd);
      const file = { patch: fixturePatch, additions: 1, deletions: 1, replacedInvalidUtf8: false };
      const snapshot = {
        source: params.source ?? "branch",
        root,
        branch: "feature",
        base: "main",
        files: [file],
        complete: true,
        unlistedFiles: 0,
        capturedAtMs: Date.now(),
      };
      if (method === "changes/summary")
        return {
          workedIn: [{ root, evidence: ["workingFolder"], status: "ready", snapshot }],
          inFolder: [],
          complete: true,
        };
      const turnFiles = (turnId: string) =>
        fixtureTurns[turnId]?.files.map((edit, index) => ({
          root,
          originalPath: edit[0],
          editId: String(index),
          patch: editPatch(turnId, edit),
          additions: edit[2],
          deletions: edit[3],
          replacedInvalidUtf8: false,
        })) ?? [{ ...file, root }];
      if (method === "changes/turn" && params.turnId) {
        const turnId = string(params.turnId);
        return {
          status: "ready",
          replyId: turnId,
          commands: 0,
          complete: true,
          unlistedFiles: 0,
          capturedAtMs: Date.now(),
          files: turnFiles(turnId),
        };
      }
      const latestTurn = string(object((thread?.entries as unknown[]).at(-1)).turnId);
      if (method === "changes/turn")
        return params.since
          ? { status: "noRecentEdits", complete: true }
          : {
              status: "ready",
              turn: { id: latestTurn, startedAtMs: 1791890000000, running: false, latest: true },
              files: turnFiles(latestTurn),
              complete: true,
              unlistedFiles: 0,
            };
      return { status: "ready", snapshot };
    }
    if (method === "model/list") return { data: catalog, nextCursor: null };
    if (method === "preferences/read" || method === "preferences/update") {
      const entries = new Map(preferences.get(this.hostId));
      let changed = false;
      if (method === "preferences/update") {
        const incoming = Object.entries(object(params.entries));
        if (!incoming.length || incoming.length > 64)
          throw new Error("Preference update requires 1 to 64 keys");
        for (const [key, value] of incoming) {
          if (!key || Buffer.byteLength(key) > 128 || /\p{Cc}/u.test(key))
            throw new Error("Invalid preference key");
          const received = preferenceEntry(value, false);
          if (!entries.has(key) && entries.size >= 64) continue;
          if (newerPreference(received, entries.get(key))) {
            entries.set(key, received);
            changed = true;
          }
        }
        preferences.set(this.hostId, entries);
      }
      const document = { entries: Object.fromEntries(entries) };
      if (changed) this.broadcast("preferences/changed", document);
      return document;
    }
    if (method === "thread/list")
      return { data: headers().filter((header) => header.modelProvider !== "claude"), nextCursor: null };
    if (method === "claude/thread/list")
      return { data: headers().filter((header) => header.modelProvider === "claude"), nextCursor: null };
    if (method === "thread/read" || method === "thread/resume") {
      const value = requireThread();
      return { thread: value.switched ? { ...value, rcConversation: switchHeader(value) } : value };
    }
    if (method === "claude/thread/liveCheckpoint")
      return { status: "unknown", threadId: requireThread().id, reason: "noLiveState" };
    if (method === "thread/subscribe") {
      const value = requireThread();
      if (value.modelProvider === "claude") throw new Error("Claude has no Codex observation subscription");
      return {
        status: "subscribed",
        subscriptionId: crypto.randomUUID(),
        thread: value,
        checkpoint: {
          liveItems: [],
          activeTurn: value.activeTurnId ? { id: value.activeTurnId } : null,
          historyUnavailable: false,
          itemsBackwardsCursor: "fixture-tail",
          turnsBackwardsCursor: null,
        },
      };
    }
    if (method === "thread/items/list") {
      const entries = requireThread().entries as { item: { id: string } }[];
      const ascending = params.sortDirection === "asc";
      const cursor =
        typeof params.cursor === "string" && params.cursor !== "fixture-tail"
          ? (JSON.parse(params.cursor) as { id: string; inclusive: boolean })
          : undefined;
      const position = cursor
        ? entries.findIndex((entry) => entry.item.id === cursor.id)
        : ascending
          ? -1
          : entries.length;
      if (cursor && position < 0) throw new Error("Invalid fixture history cursor");
      const anchor = position + (cursor?.inclusive ? (ascending ? -1 : 1) : 0);
      const limit = Number(params.limit ?? 60);
      const start = ascending ? anchor + 1 : Math.max(0, anchor - limit);
      const end = ascending ? Math.min(entries.length, start + limit) : anchor;
      const selected = entries.slice(start, end);
      const data = ascending ? selected : selected.reverse();
      const last = data.at(-1);
      const first = data[0];
      return {
        data,
        nextCursor:
          last && (ascending ? end < entries.length : start > 0)
            ? JSON.stringify({ id: last.item.id, inclusive: false })
            : null,
        backwardsCursor: first ? JSON.stringify({ id: first.item.id, inclusive: true }) : null,
      };
    }
    if (method === "thread/turns/list")
      return {
        data: [
          ...new Set((requireThread().entries as { turnId: string }[]).map((entry) => entry.turnId)),
        ].map((id) => ({
          id,
          status: requireThread().activeTurnId === id ? "inProgress" : "completed",
          ...(requireThread().switched && id === "fixture-turn-1"
            ? {
                rcSwitch: {
                  provider: "claude",
                  model: String(claudeCatalog[0]?.id),
                  revision: 2,
                  coverage: "complete",
                },
              }
            : {}),
        })),
        nextCursor: null,
      };
    if (method === "daemon/activeTurns")
      return {
        epoch,
        revision: 1,
        activeTurns: [...records.values()]
          .filter((value) => value.activeTurnId)
          .map((value) => ({ threadId: value.id, turnId: value.activeTurnId })),
        coverage: { codex: true, claude: true },
        externalActivity: { sessions: [], claudeAvailable: true, codexAvailable: true },
        agentOwners: {},
      };
    if (method === "thread/start" || method === "thread/fork") {
      const id = params.provider === "claude" ? `claude_${crypto.randomUUID()}` : crypto.randomUUID();
      const value = {
        id,
        name: null,
        preview: "New conversation",
        cwd: params.cwd ?? thread?.cwd,
        modelProvider: params.provider === "claude" ? "claude" : "openai",
        model: params.model ?? thread?.model,
        reasoningEffort: "high",
        updatedAt: Math.floor(Date.now() / 1000),
        status: { type: "idle" },
        canAcceptDirectInput: true,
        extra: { fastModeSelection: false },
        entries: method === "thread/fork" ? [...(requireThread().entries as unknown[])] : [],
        queue: [],
        questionPending: false,
        questionRevision: 1,
        activeTurnId: null,
      };
      records.set(id, value);
      return { thread: value };
    }
    if (method === "conversation/settings/update" && params.selection !== undefined) {
      const value = requireThread();
      const selection = object(params.selection) as FixtureSelection;
      const request = value.settingsRequest as { requestId: string; selection: string } | undefined;
      if (request && request.requestId === params.requestId) {
        if (request.selection !== JSON.stringify(selection))
          throw new Error("The request ID was already used for another selection");
        return { status: "saved", conversation: switchHeader(value) };
      }
      if (params.expectedRevision !== switchHeader(value).revision)
        return { status: "conflict", conversation: switchHeader(value) };
      Object.assign(value, {
        selection,
        switched: value.switched === true || selection.provider !== originSelection(value).provider,
        switchRevision: Number(value.switchRevision ?? 0) + 1,
        settingsRequest: { requestId: params.requestId, selection: JSON.stringify(selection) },
      });
      const conversation = switchHeader(value);
      this.broadcast("conversation/changed", conversation);
      return { status: "saved", conversation };
    }
    if (method === "conversation/settings/update") {
      Object.assign(requireThread(), {
        model: params.model,
        reasoningEffort: params.effort,
        extra: { fastModeSelection: params.serviceTier === "fast" },
      });
      return {
        status: thread?.activeTurnId ? "nextTurn" : "applied",
        currentTurnId: thread?.activeTurnId,
        warning: null,
      };
    }
    if (method === "thread/queue/list") return { data: requireThread().queue, nextCursor: null };
    if (method === "thread/queue/add") {
      const value = requireThread();
      const queuedSubmission = {
        id: crypto.randomUUID(),
        input: params.input,
        clientUserMessageId: params.clientUserMessageId,
      };
      (value.queue as unknown[]).push(queuedSubmission);
      this.broadcast("thread/queue/changed", { threadId: value.id });
      return { queuedSubmission };
    }
    if (method === "thread/queue/delete") {
      const value = requireThread();
      value.queue = (value.queue as Record<string, unknown>[]).filter(
        (entry) => entry.id !== params.queuedSubmissionId,
      );
      return {};
    }
    if (method === "thread/name/set") {
      requireThread().name = string(params.name);
      return {};
    }
    if (method === "thread/archive") {
      requireThread();
      records.delete(String(threadId));
      return {};
    }
    if (method === "thread/compact/start") return {};
    if (method === "turn/interrupt") {
      const value = requireThread();
      if (value.activeTurnId !== params.turnId) throw new Error("Turn is not running");
      value.activeTurnId = null;
      this.broadcast("turn/completed", {
        threadId,
        turn: { id: params.turnId, status: "interrupted", error: null },
      });
      return {};
    }
    if (method === "turn/start" || method === "turn/steer") {
      const value = requireThread();
      if (method === "turn/steer" && params.expectedTurnId !== value.activeTurnId)
        throw new Error("Turn identity changed");
      const id = String(value.activeTurnId ?? crypto.randomUUID());
      value.activeTurnId = id;
      const content = Array.isArray(params.input) ? params.input : [];
      const userItem = {
        type: "userMessage",
        id: crypto.randomUUID(),
        clientId: params.clientUserMessageId,
        content,
      };
      (value.entries as unknown[]).push({ turnId: id, item: userItem, isComplete: true });
      this.broadcast("turn/started", { threadId, turn: { id, status: "inProgress" } });
      this.broadcast("item/completed", { threadId, turnId: id, item: userItem });
      if (
        content.some(
          (input) =>
            object(input).text && String(object(input).text).includes("send_user_message_question_reply"),
        )
      )
        value.questionPending = false;
      const itemId = crypto.randomUUID();
      const text =
        'The browser sent your message through the same JSON-RPC transport used by the native app.\n\nThis fixture lets you test **streaming, questions, queueing, attachments, host switching and interrupt** without starting a production agent.\n\n```typescript\nawait gateway.call("turn/start", {\n  threadId,\n  input,\n  clientUserMessageId,\n});\n```\n\nYour prompt remains tied to this exact host and conversation.';
      this.broadcast("item/started", { threadId, turnId: id, item: agent(itemId, "", "commentary") });
      const fragments = text.match(/.{1,24}/gs) ?? [];
      fragments.forEach((delta, index) => {
        this.later(120 + index * 75, () => {
          if (value.activeTurnId === id)
            this.broadcast("item/agentMessage/delta", { threadId, turnId: id, itemId, delta });
        });
      });
      this.later(250 + fragments.length * 75, () => {
        if (value.activeTurnId !== id) return;
        const result = agent(itemId, text);
        (value.entries as unknown[]).push({ turnId: id, item: result, isComplete: true });
        this.broadcast("item/completed", { threadId, turnId: id, item: result });
        value.activeTurnId = null;
        this.broadcast("thread/tokenUsage/updated", {
          threadId,
          tokenUsage: {
            total: { totalTokens: 3200 },
            last: { totalTokens: 3200, inputTokens: 2900, outputTokens: 300 },
            modelContextWindow: 128000,
          },
        });
        this.broadcast("turn/completed", { threadId, turn: { id, status: "completed", error: null } });
        this.broadcast("conversation/questions/changed", { threadId });
      });
      return method === "turn/start" ? { turn: { id, status: "inProgress" } } : { turnId: id };
    }
    if (method === "conversation/questions/read") {
      const queries = Array.isArray(params.queries) ? params.queries : [];
      return {
        threads: queries.map((query) => {
          const id = String(object(query).threadId);
          const value = records.get(id);
          const pending = value?.questionPending === true;
          return {
            threadId: id,
            epoch,
            revision: Number(value?.questionRevision ?? 1),
            coverage: "ready",
            records:
              value &&
              (value.entries as Record<string, unknown>[]).some(
                (entry) => object(entry.item).id === "question-1",
              )
                ? [
                    {
                      itemId: "question-1",
                      turnId: "fixture-turn-1",
                      revision: Number(value.questionRevision),
                      questions: [
                        {
                          index: 0,
                          title: "Which appearance feels best for the browser?",
                          options: ["Paper (Recommended)", "Midnight Ocean"],
                          resolution: pending ? "pending" : "dismissed",
                          answer: null,
                        },
                      ],
                    },
                  ]
                : [],
            pendingItemIds: pending ? ["question-1"] : [],
            missingItemIds: [],
          };
        }),
      };
    }
    if (method === "conversation/question/dismiss") {
      const value = requireThread();
      if (params.expectedEpoch !== epoch || params.expectedRecordRevision !== value.questionRevision)
        return { status: "conflict" };
      value.questionPending = false;
      value.questionRevision = Number(value.questionRevision) + 1;
      this.broadcast("conversation/questions/changed", { threadId });
      return { status: "applied", epoch };
    }
    if (method === "account/rateLimits/read")
      return {
        rateLimits: {
          primary: { usedPercent: 18, windowDurationMins: 300, resetsAt: 1791896400 },
          secondary: { usedPercent: 37, windowDurationMins: 10080, resetsAt: 1792100000 },
        },
      };
    if (method === "fs/readDirectory")
      return {
        entries: ["RemoteCoder", "Core", "web-client", "docs"].map((fileName) => ({
          fileName,
          isDirectory: true,
          isFile: false,
        })),
      };
    throw new Error(`Fixture method unavailable: ${method}`);
  }
  close() {
    this.closed = true;
    for (const timer of this.timers) clearTimeout(timer);
    this.timers.clear();
    emitters.get(this.hostId)?.delete(this.emit);
  }
}

export const fixturePDF = Buffer.from(
  "JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA2MDAgNDAwXSAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA0IDAgUiA+PiA+PiAvQ29udGVudHMgNSAwIFIgPj4KZW5kb2JqCjQgMCBvYmoKPDwgL1R5cGUgL0ZvbnQgL1N1YnR5cGUgL1R5cGUxIC9CYXNlRm9udCAvSGVsdmV0aWNhID4+CmVuZG9iago1IDAgb2JqCjw8IC9MZW5ndGggNTEgPj4Kc3RyZWFtCkJUIC9GMSAyMiBUZiA0MCAzMDAgVGQgKEJyb3dzZXIgUERGIHByZXZpZXcpIFRqIEVUCmVuZHN0cmVhbQplbmRvYmoKeHJlZgowIDYKMDAwMDAwMDAwMCA2NTUzNSBmIAowMDAwMDAwMDA5IDAwMDAwIG4gCjAwMDAwMDAwNTggMDAwMDAgbiAKMDAwMDAwMDExNSAwMDAwMCBuIAowMDAwMDAwMjQxIDAwMDAwIG4gCjAwMDAwMDAzMTEgMDAwMDAgbiAKdHJhaWxlcgo8PCAvU2l6ZSA2IC9Sb290IDEgMCBSID4+CnN0YXJ0eHJlZgo0MTEKJSVFT0YK",
  "base64",
);
