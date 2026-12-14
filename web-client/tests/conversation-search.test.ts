import { afterEach, expect, jest, test } from "bun:test";
import {
  emphasizedExcerpt,
  isSearchComplete,
  searchQuery,
  searchStatusSummary,
} from "../src/workspace/conversation-search";
import { Workspace } from "../src/workspace/workspace";
import {
  cleanupWorkspaces,
  deferred,
  Harness,
  header,
  host,
  MemoryStorage,
  setup,
  workspaces,
} from "./fixtures/workspace";

afterEach(() => {
  cleanupWorkspaces();
  jest.useRealTimers();
});

const nextEventLoop = setImmediate;

async function advance(ms: number) {
  jest.advanceTimersByTime(ms);
  await new Promise<void>((resolve) => nextEventLoop(resolve));
}

const miniId = "951cf548-266d-44ee-ade4-af5a9a7939ba";
const linuxId = "77b2ca83-784f-4478-af98-539db1f44523";
const standaloneId = "b160bef5-a131-4e29-9bb4-cc191e16049e";
const unknownId = "44232dfc-a894-4ac7-aea4-ac1b46cebb70";
const keyword = "sessions/conversations/search";
const meaning = "sessions/conversations/searchByMeaning";

function fixture(handlers: Record<string, NonNullable<Harness["handler"]>>, storage = new MemoryStorage()) {
  const harnesses = new Map<string, Harness>();
  const workspace = new Workspace((configuration, event) => {
    const harness = new Harness(event);
    harness.handler = handlers[configuration.id];
    harnesses.set(configuration.id, harness);
    return harness;
  }, storage);
  workspaces.push(workspace);
  workspace.configureHosts(Object.keys(handlers).map(host));
  const requests = (id: string, method: string) =>
    harnesses
      .get(id)
      ?.calls.filter((call) => call.method === method)
      .map((call) => call.params);
  const rows = (kind: "titles" | "messages" | "meaning") =>
    workspace.getSnapshot().search.sections.find((section) => section.kind === kind)?.rows ?? [];
  workspace.openDrawer();
  return { workspace, requests, rows };
}

const info = (hostId: string, conversationSearchOwnerId?: string, enableMeaning = false) => ({
  hostId,
  conversationSearchOwnerId,
  conversationSearch: true,
  conversationSearchByMeaning: enableMeaning,
});
const hit = (threadId: string, hostId = miniId) => ({
  hostId,
  threadId,
  sessionKey: `${hostId}:${threadId}`,
  title: threadId,
  hit: { itemKey: `item-${threadId}`, excerpt: "gateway result" },
});
const reply = (conversations: unknown[] = []) => ({ schemaVersion: 1, conversations });

test("queries keep eight distinct terms and the excerpt keeps leading context around emphasized terms", () => {
  const query = searchQuery("  Alpha alpha beta c d e f g h i j ");
  expect(query?.terms).toEqual(["Alpha", "beta", "c", "d", "e", "f", "g", "h"]);
  expect(searchQuery("   ")).toBeUndefined();
  const excerpt = emphasizedExcerpt(
    searchQuery("gateway") ?? { terms: [], text: "", meaningText: "" },
    "We spent a long while discussing unrelated things before the gateway restarted",
  );
  expect(excerpt.map((segment) => segment.text).join("")).toBe("…things before the gateway restarted");
  expect(excerpt.filter((segment) => segment.strong).map((segment) => segment.text)).toEqual(["gateway"]);
});

test("one catalog keeps ranked results and opens a delegated hit on its exact origin", async () => {
  jest.useFakeTimers();
  const search = deferred<unknown>();
  const { workspace, requests, rows } = fixture({
    mini: (method) => {
      if (method === "host/info") return info(miniId, miniId, true);
      if (method === keyword) return search.promise;
      if (method === meaning)
        return reply([
          hit("parent", linuxId),
          hit("rank-12"),
          hit("semantic"),
          hit("preview title"),
          hit("hidden title"),
        ]);
      return undefined;
    },
    linux: (method, params) => {
      if (method === "host/info") return info(linuxId, miniId, true);
      if (method === "thread/list")
        return { data: [{ ...header("cached"), name: "Gateway cached title" }], nextCursor: null };
      if (method === "thread/read" && params.threadId === "child") return { thread: header("child") };
      if (method === "sessions/locate") return { threadId: "child", turnId: "t1", itemId: "hit" };
      if (method === "thread/items/list" && params.threadId === "child") {
        return {
          data: [
            { turnId: "t1", isComplete: true, item: { type: "agentMessage", id: "hit", text: "gateway" } },
          ],
          nextCursor: null,
          backwardsCursor: null,
        };
      }
      return undefined;
    },
  });
  await workspace.refreshHost("linux");
  workspace.setDrawerQuery("gateway");
  expect(rows("titles").map((row) => row.address.threadId)).toEqual(["cached"]);
  await advance(199);
  expect(requests("mini", keyword)).toEqual([]);
  await advance(1);
  expect(requests("mini", keyword)).toEqual([{ query: "gateway", limit: 50 }]);
  await advance(399);
  expect(requests("mini", meaning)).toEqual([]);
  await advance(1);
  expect(requests("mini", meaning)).toEqual([{ query: "gateway", limit: 20 }]);
  expect(requests("linux", keyword)).toEqual([]);
  expect(requests("linux", meaning)).toEqual([]);
  expect(requests("mini", "cluster/list")).toEqual([]);
  expect(rows("meaning")).toEqual([]);
  const parent = { ...hit("parent", linuxId), hit: { itemKey: "child-key", agentThreadId: "child" } };
  search.resolve(
    reply([
      parent,
      ...Array.from({ length: 11 }, (_, i) => hit(`rank-${i + 2}`)),
      ...["gateway-title", "another title", "preview title", "hidden title"].map((title) => ({
        ...hit(title),
        titleMatch: true,
      })),
      hit("unverified", unknownId),
    ]),
  );
  await advance(0);
  expect(rows("titles").map((row) => row.address.threadId)).toEqual([
    "cached",
    "gateway-title",
    "another title",
    "preview title",
    "hidden title",
  ]);
  expect(rows("messages")).toHaveLength(12);
  expect(rows("messages")[0]).toMatchObject({
    address: { hostId: "linux", threadId: "parent" },
    openingAddress: { hostId: "linux", threadId: "child" },
    itemKey: "child-key",
  });
  expect(rows("meaning").map((row) => row.address.threadId)).toEqual(["rank-12", "semantic", "hidden title"]);
  workspace.revealSearchSection("titles");
  workspace.revealSearchSection("messages");
  expect(rows("messages").at(-1)?.id).not.toBe(rows("meaning")[0]?.id);
  expect(rows("meaning").map((row) => row.address.threadId)).toEqual(["rank-12", "semantic", "hidden title"]);
  const row = rows("messages")[0];
  if (!row) throw new Error("Missing delegated hit");
  await workspace.openSearchResult(row);
  expect(requests("linux", "sessions/locate")).toEqual([{ itemKey: "child-key" }]);
  expect(requests("mini", "sessions/locate")).toEqual([]);
  expect(workspace.getSnapshot().reveal).toMatchObject({
    address: { hostId: "linux", threadId: "child" },
    rowId: "hit",
  });
});

test("independent catalogs use configured order and resolve only unique verified identities", async () => {
  jest.useFakeTimers();
  const first = deferred<unknown>();
  const { workspace, rows, requests } = fixture({
    mini: (method) => {
      if (method === "host/info") return info(miniId);
      if (method === keyword) return first.promise;
      return undefined;
    },
    [unknownId]: (method) => {
      if (method === "host/info") return { conversationSearch: true };
      if (method === "cluster/list") return { self: { hostId: standaloneId } };
      if (method === keyword) return reply([hit("earlier reply", standaloneId), hit("client id", unknownId)]);
      return undefined;
    },
  });
  workspace.setDrawerQuery("gateway");
  await advance(200);
  expect(requests(unknownId, keyword)).toEqual([{ query: "gateway", limit: 50 }]);
  first.resolve(reply([hit("first catalog")]));
  await advance(0);
  expect(rows("messages").map((row) => row.address.threadId)).toEqual(["first catalog", "earlier reply"]);
});

test("an ambiguous named owner never starts a search", async () => {
  jest.useFakeTimers();
  const { workspace, requests } = fixture({
    first: (method) => (method === "host/info" ? info(miniId, miniId) : undefined),
    second: (method) => (method === "host/info" ? info(miniId, miniId) : undefined),
    linux: (method) => (method === "host/info" ? info(linuxId, miniId) : undefined),
  });
  workspace.setDrawerQuery("gateway");
  await advance(600);
  expect(requests("first", keyword)).toEqual([]);
  expect(requests("second", keyword)).toEqual([]);
  expect(requests("linux", keyword)).toEqual([]);
  expect(searchStatusSummary(workspace.getSnapshot().search.status)).toContain("Message search unavailable");
});

test("a failed host/info retries on a subsequent query and late results stay fenced", async () => {
  jest.useFakeTimers();
  let online = false;
  const superseded = deferred<unknown>();
  const { workspace, rows, requests } = fixture({
    mini: (method, params) => {
      if (method === "host/info") {
        if (!online) throw new Error("Offline");
        return info(miniId, miniId);
      }
      if (method === keyword)
        return params.query === "gateway again" ? superseded.promise : reply([hit(String(params.query))]);
      return undefined;
    },
    linux: (method) => {
      if (method === "host/info") return info(linuxId, miniId);
      if (method === "thread/list")
        return { data: [{ ...header("cached"), name: "Gateway cached title" }], nextCursor: null };
      return undefined;
    },
  });
  await workspace.refreshHost("linux");
  workspace.setDrawerQuery("gateway");
  await advance(600);
  expect(rows("titles")).toHaveLength(1);
  expect(searchStatusSummary(workspace.getSnapshot().search.status)).toContain("Message search unavailable");
  expect(requests("mini", keyword)).toEqual([]);
  expect(requests("linux", keyword)).toEqual([]);

  online = true;
  workspace.setDrawerQuery("gateway again");
  await advance(200);
  expect(requests("mini", keyword)).toEqual([{ query: "gateway again", limit: 50 }]);
  workspace.setDrawerQuery("replacement");
  await advance(200);
  superseded.resolve(reply([hit("stale")]));
  await advance(0);
  expect(rows("messages").map((row) => row.address.threadId)).toEqual(["replacement"]);
});

test("suspending search keeps settled rows and resumes an interrupted query once", async () => {
  jest.useFakeTimers();
  let replace = false;
  const pending = deferred<unknown>();
  const { workspace, rows, requests } = fixture({
    mini: (method, { query }) => {
      if (method === "host/info") return info(miniId, miniId, true);
      if (method === keyword)
        return query === "pending" && !replace ? pending.promise : reply([hit(String(query))]);
      if (method === meaning) return reply();
      return undefined;
    },
  });
  workspace.setDrawerQuery("initial");
  await advance(600);
  workspace.closeDrawer();
  expect(rows("messages").map((row) => row.address.threadId)).toEqual(["initial"]);
  workspace.openDrawer();
  await advance(600);
  expect(requests("mini", keyword)).toHaveLength(1);
  expect(requests("mini", meaning)).toHaveLength(1);

  workspace.setDrawerQuery("pending");
  await advance(200);
  workspace.closeDrawer();
  pending.resolve(reply([hit("interrupted")]));
  await advance(600);
  expect(rows("messages")).toEqual([]);
  replace = true;
  workspace.openDrawer();
  await advance(600);
  expect(requests("mini", keyword)).toEqual(
    ["initial", "pending", "pending"].map((query) => ({ query, limit: 50 })),
  );
  expect(rows("messages").map((row) => row.address.threadId)).toEqual(["pending"]);
});

test("a retained origin survives reload while offline and is invalidated on removal or rebinding", async () => {
  jest.useFakeTimers();
  const storage = new MemoryStorage();
  const first = fixture(
    {
      mini: (method) => (method === "host/info" ? info(miniId, miniId) : undefined),
      linux: (method) => (method === "host/info" ? info(linuxId, miniId) : undefined),
    },
    storage,
  );
  await advance(0);
  first.workspace.dispose();
  const { workspace, requests, rows } = fixture(
    {
      mini: (method) => {
        if (method === "host/info") return info(miniId, miniId);
        if (method === keyword)
          return {
            ...reply([hit("offline origin", linuxId)]),
            mirrorSync: [{ hostId: linuxId, state: "synced" }],
          };
        return undefined;
      },
      linux: (method) => {
        if (method === "host/info") throw new Error("Offline");
        return undefined;
      },
    },
    storage,
  );
  workspace.setDrawerQuery("gateway");
  await advance(200);
  const row = rows("messages")[0];
  if (!row) throw new Error("Missing retained origin");
  expect(row.address.hostId).toBe("linux");
  expect(workspace.getSnapshot().search.status.unansweredHosts).toEqual([]);
  await expect(workspace.openSearchResult(row)).rejects.toThrow("Reconnect linux");
  expect(requests("linux", "sessions/locate")).toEqual([]);
  workspace.configureHosts([host("mini"), { ...host("linux"), url: "https://new.example" }]);
  await advance(200);
  expect(rows("messages")).toEqual([]);
  await expect(workspace.openSearchResult(row)).rejects.toThrow("no longer available");
  workspace.configureHosts([host("mini")]);
  workspace.configureHosts([host("mini"), host("linux")]);
  await advance(200);
  expect(rows("messages")).toEqual([]);
  expect(requests("mini", keyword)).toHaveLength(1);
});

test("mirror coverage and truncated work stay separate from legacy and meaning failures", async () => {
  jest.useFakeTimers();
  let coverage: unknown;
  let truncated = false;
  let meaningOnline = true;
  const { workspace, rows } = fixture({
    mini: (method) => {
      if (method === "host/info") return info(miniId, miniId, true);
      if (method === keyword) return { ...reply(), mirrorSync: coverage, truncated };
      if (method === meaning) {
        if (!meaningOnline) throw new Error("Meaning unavailable");
        return reply();
      }
      return undefined;
    },
    linux: (method) => (method === "host/info" ? info(linuxId, miniId) : undefined),
  });
  for (const state of ["pending", "failed", "unknown", "synced", undefined]) {
    coverage = state && [{ hostId: linuxId, state }];
    workspace.setDrawerQuery(`gateway ${state}`);
    await advance(600);
    const { status } = workspace.getSnapshot().search;
    expect(rows("messages")).toEqual([]);
    expect(status.partialHosts).toEqual(state === "failed" || state === "pending" ? ["linux"] : []);
    expect(status.unknownMirrorHosts).toEqual(state === "unknown" ? ["linux"] : []);
    expect(isSearchComplete(status)).toBe(!state || state === "synced");
  }
  truncated = true;
  meaningOnline = false;
  workspace.setDrawerQuery("new query");
  await advance(600);
  expect(workspace.getSnapshot().search.status).toMatchObject({
    partialHosts: ["mini"],
    failedMeaningHosts: ["mini"],
  });
});

test("Ask an agent starts a new chat that sends the native search prompt", async () => {
  const { workspace, harness } = await setup();
  await workspace.askAgentToSearch(" flaky deploy ");
  const start = harness.calls.find((call) => call.method === "turn/start");
  expect(JSON.stringify(start?.params)).toContain("<search_query>\\nflaky deploy\\n</search_query>");
});

test("a failing legacy identity read still allows direct keyword search", async () => {
  jest.useFakeTimers();
  const { workspace, requests } = fixture({
    mini: (method) => {
      if (method === "host/info") return { conversationSearch: true };
      if (method === "cluster/list") throw new Error("cluster/list is unsupported");
      if (method === keyword) return reply();
      return undefined;
    },
  });
  workspace.setDrawerQuery("gateway");
  await advance(200);
  expect(requests("mini", keyword)).toEqual([{ query: "gateway", limit: 50 }]);
  expect(isSearchComplete(workspace.getSnapshot().search.status)).toBe(true);
});

test("meaning settles independently when keyword search fails", async () => {
  jest.useFakeTimers();
  const { workspace, rows } = fixture({
    mini: (method) => {
      if (method === "host/info") return info(miniId, miniId, true);
      if (method === keyword) throw new Error("Keyword unavailable");
      if (method === meaning) return reply([hit("semantic")]);
      return undefined;
    },
  });
  workspace.setDrawerQuery("gateway");
  await advance(600);
  expect(rows("meaning").map((row) => row.address.threadId)).toEqual(["semantic"]);
  expect(workspace.getSnapshot().search.status).toMatchObject({
    searching: false,
    unansweredHosts: ["mini"],
    failedMeaningHosts: [],
  });
});

test("unresolved owners and independent outages both show, and unknown mirror coverage names its origin", async () => {
  jest.useFakeTimers();
  const { workspace } = fixture({
    linux: (method) => {
      if (method === "host/info") return info(linuxId, unknownId);
      return undefined;
    },
    standalone: (method) => {
      if (method === "host/info") return info(standaloneId);
      if (method === keyword) return { ...reply(), mirrorSync: [{ hostId: unknownId, state: "unknown" }] };
      return undefined;
    },
    mini: (method) => {
      if (method === "host/info") throw new Error("Offline");
      return undefined;
    },
  });
  workspace.setDrawerQuery("gateway");
  await advance(600);
  const { status } = workspace.getSnapshot().search;
  expect(searchStatusSummary(status)).toContain("Message search unavailable");
  expect(searchStatusSummary(status)).toContain("Message search unavailable on mini");
  expect(searchStatusSummary(status)).toContain(`Search coverage unknown on ${unknownId}`);
  expect(status.partialHosts).toEqual([]);
  expect(isSearchComplete(status)).toBe(false);
});

test("a cached local title can open while its gateway search metadata is offline", async () => {
  jest.useFakeTimers();
  const { workspace, rows } = fixture({
    mini: (method) => {
      if (method === "host/info") throw new Error("Offline");
      if (method === "thread/list")
        return { data: [{ ...header("cached"), name: "Gateway cached title" }], nextCursor: null };
      return undefined;
    },
  });
  await workspace.refreshHost("mini");
  workspace.setDrawerQuery("gateway");
  const row = rows("titles")[0];
  if (!row) throw new Error("Missing cached title");
  await expect(workspace.openSearchResult(row)).resolves.toBe(true);
  expect(workspace.getSnapshot().selected).toMatchObject({ hostId: "mini", threadId: "cached" });
});

test("item opening checks older pages before falling back to a known turn and skips a location without either ID", async () => {
  jest.useFakeTimers();
  const entry = (id: string, turnId: string) => ({
    turnId,
    isComplete: true,
    item: { type: "agentMessage", id, text: id },
  });
  const { workspace, rows, requests } = fixture({
    mini: (method, params) => {
      if (method === "host/info") return info(miniId, miniId);
      if (method === keyword) return reply([hit("exact"), hit("fallback"), hit("unlinked")]);
      if (method === "thread/read") return { thread: header(String(params.threadId)) };
      if (method === "sessions/locate") {
        if (params.itemKey === "item-exact")
          return { threadId: "exact", itemId: "older-hit", turnId: "turn" };
        if (params.itemKey === "item-fallback")
          return { threadId: "fallback", itemId: "missing", turnId: "turn" };
        return { threadId: "unlinked", itemId: null, turnId: null };
      }
      if (method === "thread/items/list") {
        if (params.cursor !== "older")
          return {
            data: [entry("unrelated", "unrelated-turn"), entry("recent", "turn")],
            nextCursor: "older",
            backwardsCursor: null,
          };
        return { data: [entry("older-hit", "another-turn")], nextCursor: null, backwardsCursor: "tail" };
      }
      return undefined;
    },
  });
  workspace.setDrawerQuery("gateway");
  await advance(200);
  for (const [thread, target] of [
    ["exact", "older-hit"],
    ["fallback", "recent"],
    ["unlinked", undefined],
  ] as const) {
    const row = rows("messages").find(({ address }) => address.threadId === thread);
    if (!row) throw new Error(`Missing ${thread} result`);
    await workspace.openSearchResult(row);
    const reveal = workspace.getSnapshot().reveal;
    if (target) {
      expect(reveal).toMatchObject({ address: { threadId: thread }, rowId: target });
      if (reveal) workspace.clearReveal(reveal.id);
    } else {
      expect(reveal).toBeUndefined();
      expect(
        requests("mini", "thread/items/list")?.filter(({ threadId }) => threadId === thread),
      ).toHaveLength(1);
    }
  }
});
