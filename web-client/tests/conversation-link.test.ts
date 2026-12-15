import { afterEach, expect, test } from "bun:test";
import { Window as TestWindow } from "happy-dom";
import { WorkspaceEntry } from "../src/ui/selection-restore";
import { conversationLink } from "../src/workspace/conversation-link";
import { Workspace } from "../src/workspace/workspace";
import {
  cleanupWorkspaces,
  deferred,
  Harness,
  header,
  host,
  MemoryStorage,
  workspaces,
} from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const gateway = "10000000-0000-4000-8000-000000000001";
const other = "20000000-0000-4000-8000-000000000002";
const route = `#/chat/conversation?host=${gateway}&`;
const fresh = `${route}cwd=%2Fwork%2Fa%20%26%20b&draft=From%20dashboard`;
const existing = `${route}thread=shared&draft=From%20dashboard`;

function fixture(handler?: Harness["handler"], storage = new MemoryStorage()) {
  const calls: string[] = [];
  const workspace = new Workspace((configuration, event) => {
    const rpc = new Harness(event);
    rpc.handler = (method, params) => {
      calls.push(method);
      if (configuration.id === "first") return method === "host/info" ? { hostId: other } : undefined;
      const custom = handler?.(method, params);
      if (custom !== undefined) return custom;
      if (method === "host/info") return { hostId: gateway };
      if (method === "thread/read") return { thread: header(String(params.threadId)) };
      if (method === "claude/thread/liveCheckpoint") return { threadId: params.threadId, status: "unknown" };
    };
    return rpc;
  }, storage);
  workspaces.push(workspace);
  workspace.configureHosts([host("first"), host("destination")]);
  workspace.loadHosts = async () => {};
  return { workspace, calls, storage };
}

test("conversation links preserve opaque IDs, literal plus signs and exactly one decoding pass", () => {
  expect(
    conversationLink(`${route}thread=one%2Ftwo&item=id%26%23&draft=C%2B+%20%26%20%C3%A5%0A%2526`),
  ).toEqual({
    gatewayId: gateway,
    threadId: "one/two",
    itemKey: "id&#",
    draft: "C++ & å\n%26",
  });
  for (const query of [
    "thread=",
    "thread=a&thread=b",
    "thread=a&cwd=/",
    "cwd=relative",
    "cwd=/a%00b",
    "cwd=/&item=i",
    "thread=a&draft=%FF",
    "thread=a&draft=x&draft=y",
    "thread=a&host=x",
    "thread=a&send=true",
  ])
    expect(() => conversationLink(route + query)).toThrow();
});

test("cold discovery routes to the exact host and Claude thread and reveals the linked item", async () => {
  const identity = deferred<unknown>();
  const threadId = "claude_example";
  const { workspace, calls } = fixture((method, params) => {
    if (method === "host/info") return identity.promise;
    if (method === "sessions/locate" && params.itemKey === "example") return { threadId, itemId: "match" };
    if (method === "thread/items/list")
      return {
        data: [
          { item: { id: "match", type: "agentMessage", text: "Found" }, turnId: "turn", isComplete: true },
        ],
        nextCursor: null,
      };
  });
  const opening = workspace.openConversationLink(`${route}thread=${threadId}&item=example&draft=Question`);
  expect(workspace.getSnapshot().selected).toBeUndefined();
  identity.resolve({ hostId: gateway });
  await opening;
  await new Promise<void>((resolve) => setImmediate(resolve));
  expect(workspace.getSnapshot().selected).toEqual({ hostId: "destination", threadId });
  expect(workspace.getSnapshot().reveal?.rowId).toBe("match");
  expect(workspace.draft).toMatchObject({ text: "Question", provider: "claude" });
  expect(calls).toContain("claude/thread/liveCheckpoint");
  expect(calls.filter((method) => /\/(start|steer|enqueue|submit)$/.test(method))).toEqual([]);
});

test("opening again preserves settings, attachments and existing text, appending only one paragraph", async () => {
  const { workspace, calls } = fixture();
  await workspace.selectConversation({ hostId: "destination", threadId: "shared" });
  const previous = {
    text: "Keep me ",
    attachments: [{ id: "file", name: "file.txt", path: "/work/file.txt" }],
    model: "chosen",
    fast: true,
    effort: "low",
    serviceTier: "fast",
  };
  workspace.updateDraft(previous);
  workspace.newConversation();
  await workspace.openConversationLink(existing);
  await workspace.openConversationLink(existing);
  expect(workspace.draft).toMatchObject({ ...previous, text: "Keep me \n\nFrom dashboard" });
  expect(calls.filter((method) => /\/(start|steer|enqueue|submit)$/.test(method))).toEqual([]);
});

test("capture before unlock survives a reload, takes precedence over restoration, and is consumed once", async () => {
  const browser = new TestWindow({ url: "https://example.test/" });
  const tab = browser as unknown as Window;
  try {
    const { workspace, storage, calls } = fixture();
    workspace.selectHost("destination");
    workspace.updateDraft({ text: "Other draft" });
    const old = workspace.draftKey;
    workspace.flushDrafts();
    const focused: string[] = [];
    const entry = new WorkspaceEntry(workspace, tab, (key) => focused.push(key));
    await entry.enterWorkspace();
    entry.saveSelection(workspace.getSnapshot());
    tab.history.replaceState(null, "", fresh);
    new WorkspaceEntry(workspace, tab, (key) => focused.push(key)).capture();
    expect(tab.location.hash).toBe("");
    expect(workspace.draft.text).toBe("Other draft");
    const unlocked = new WorkspaceEntry(workspace, tab, (key) => focused.push(key));
    await unlocked.enterWorkspace();
    const key = workspace.draftKey;
    expect(key).not.toBe(old);
    expect(focused).toEqual([key]);
    expect(workspace.draft).toMatchObject({ text: "From dashboard", cwd: "/work/a & b" });
    expect(workspace.selectedHost?.host.id).toBe("destination");
    expect(workspace.getSnapshot().drafts.get(old)?.text).toBe("Other draft");
    expect(calls).not.toContain("thread/start");
    cleanupWorkspaces();
    const next = fixture(undefined, storage).workspace;
    const reloaded = new WorkspaceEntry(next, tab, (key) => focused.push(key));
    await reloaded.enterWorkspace();
    expect(next.draftKey).toBe(key);
    expect(next.draft.text).toBe("From dashboard");
    expect(focused).toEqual([key]);
    tab.history.replaceState(null, "", existing);
    await reloaded.capture();
    expect(next.getSnapshot().selected?.threadId).toBe("shared");
    expect(focused).toEqual([key, next.draftKey]);
    tab.history.replaceState(null, "", `${route}cwd=relative`);
    await reloaded.capture();
    expect(next.getSnapshot().error).toContain("Invalid conversation link");
    expect(next.draft.text).toBe("From dashboard");
  } finally {
    browser.close();
  }
});

test("a superseding selection survives a reload while the old link is still waiting", async () => {
  const browser = new TestWindow({ url: "https://example.test/" });
  const tab = browser as unknown as Window;
  try {
    const read = deferred<unknown>();
    const started = deferred<void>();
    const { workspace, storage } = fixture((method) => {
      if (method === "thread/read") {
        started.resolve();
        return read.promise;
      }
    });
    const entry = new WorkspaceEntry(workspace, tab, () => {});
    await entry.enterWorkspace();
    tab.history.replaceState(null, "", `${route}thread=waiting&draft=Old`);
    const opening = entry.capture();
    await started.promise;
    workspace.newConversation();
    workspace.updateDraft({ text: "New" });
    entry.saveSelection(workspace.getSnapshot());
    workspace.flushDrafts();
    const reloaded = fixture(undefined, storage).workspace;
    await new WorkspaceEntry(reloaded, tab, () => {}).enterWorkspace();
    expect(reloaded.draft.text).toBe("New");
    read.resolve({ thread: header("waiting") });
    await opening;
    expect(workspace.draft.text).toBe("New");
  } finally {
    browser.close();
  }
});

test("invalid, ambiguous, cached offline and read-only destinations never redirect or write", async () => {
  const { workspace, storage } = fixture();
  await workspace.openConversationLink(existing);
  const duplicate = fixture((method) => (method === "host/info" ? { hostId: other } : undefined)).workspace;
  await expect(duplicate.openConversationLink(existing.replace(gateway, other))).rejects.toThrow("unique");
  for (const handler of [
    (method: string) => {
      if (method === "host/info") throw new Error("offline");
    },
    (method: string) =>
      method === "thread/read" ? { thread: { ...header(), canAcceptDirectInput: false } } : undefined,
    (method: string) => (method === "thread/read" ? { thread: header("wrong") } : undefined),
  ]) {
    const next = fixture(handler, storage).workspace;
    next.updateDraft({ text: "Untouched" });
    await expect(next.openConversationLink(existing.replace("From%20dashboard", "Other"))).rejects.toThrow();
    expect(next.getSnapshot().selected).toBeUndefined();
    expect(next.draft.text).toBe("Untouched");
  }
  await expect(workspace.openConversationLink(existing.replace(gateway, "invalid"))).rejects.toThrow();
});

test("manual navigation supersedes a pending thread read and a cold gateway lookup", async () => {
  const read = deferred<unknown>();
  const requested = deferred<void>();
  const { workspace } = fixture((method) => {
    if (method === "thread/read") {
      requested.resolve();
      return read.promise;
    }
  });
  const opening = workspace.openConversationLink(existing);
  await requested.promise;
  workspace.newConversation();
  workspace.updateDraft({ text: "Typed" });
  read.resolve({ thread: header() });
  expect(await opening).toBeUndefined();
  expect(workspace.draft.text).toBe("Typed");
  const identity = deferred<unknown>();
  const cold = fixture((method) => (method === "host/info" ? identity.promise : undefined)).workspace;
  const pending = cold.openConversationLink(fresh);
  cold.newConversation();
  const key = cold.draftKey;
  identity.resolve({ hostId: gateway });
  await pending;
  expect(cold.draftKey).toBe(key);
});
