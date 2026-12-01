import { afterEach, expect, test } from "bun:test";
import { emphasizedExcerpt, searchQuery } from "../src/workspace/conversation-search";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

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

test("search fans out across hosts, maps origin identities and opens the exact hit", async () => {
  const { workspace, harnesses } = await setup(["mini", "linux"]);
  const mini = harnesses.get("mini");
  const linux = harnesses.get("linux");
  if (!mini || !linux) throw new Error("missing harness");
  mini.handler = (method, params) => {
    if (method === "host/info")
      return { homeDirectory: "/home", conversationSearch: true, conversationSearchByMeaning: true };
    if (method === "cluster/list") return { self: { hostId: "uuid-mini" }, members: [] };
    if (method === "sessions/conversations/search")
      return {
        schemaVersion: 1,
        truncated: true,
        conversations: [
          {
            sessionKey: "s1",
            hostId: "uuid-mini",
            provider: "codex",
            threadId: "shared",
            title: null,
            cwd: "/workspace/app",
            lastAt: "2026-11-30T10:00:00Z",
            titleMatch: false,
            hitCount: 4,
            hit: { itemKey: "k1", excerpt: "the gateway restarted", agentThreadId: null },
          },
          {
            sessionKey: "s2",
            hostId: "uuid-unknown",
            provider: "codex",
            threadId: "elsewhere",
            title: "Gateway",
            cwd: null,
            lastAt: null,
            titleMatch: true,
            hitCount: 0,
            hit: null,
          },
        ],
      };
    if (method === "sessions/conversations/searchByMeaning")
      return {
        schemaVersion: 1,
        conversations: [
          {
            sessionKey: "s1",
            hostId: "uuid-mini",
            provider: "codex",
            threadId: "shared",
            title: "Duplicate",
            cwd: null,
            lastAt: null,
            excerpt: "already listed",
          },
          {
            sessionKey: "s3",
            hostId: "uuid-mini",
            provider: "codex",
            threadId: "meaning",
            title: "Restart plan",
            cwd: "/workspace",
            lastAt: null,
            excerpt: "rolling restarts",
          },
        ],
      };
    if (method === "sessions/locate") return { threadId: "shared", turnId: "t1", itemId: "hit" };
    if (method === "thread/items/list" && params.threadId === "shared")
      return params.cursor === "tail"
        ? {
            data: [
              { turnId: "t1", isComplete: true, item: { type: "agentMessage", id: "hit", text: "gateway" } },
            ],
            nextCursor: null,
            backwardsCursor: null,
          }
        : undefined;
    return undefined;
  };
  linux.handler = (method) => {
    if (method === "host/info") return { homeDirectory: "/home" };
    if (method === "cluster/list") return { self: { hostId: "uuid-linux" }, members: [] };
    return undefined;
  };
  workspace.setDrawerQuery("gateway");
  expect(workspace.getSnapshot().search).toMatchObject({ active: true, painted: false });
  await wait(300);
  const keyword = workspace.getSnapshot().search;
  expect(keyword.painted).toBe(true);
  const messages = keyword.sections.find((section) => section.kind === "messages")?.rows ?? [];
  expect(messages).toHaveLength(1);
  expect(messages[0]).toMatchObject({
    address: { hostId: "mini", threadId: "shared" },
    headline: { kind: "title", text: "Conversation" },
    folder: "app",
    hostName: "mini",
    additionalHitCount: 3,
    itemKey: "k1",
  });
  expect(keyword.sections.find((section) => section.kind === "titles")?.rows).toEqual([]);
  await wait(600);
  const settled = workspace.getSnapshot().search;
  expect(settled.status).toMatchObject({
    searching: false,
    partialHosts: ["mini"],
    unsupportedHosts: ["linux"],
  });
  expect(
    settled.sections.find((section) => section.kind === "meaning")?.rows.map((row) => row.address),
  ).toEqual([{ hostId: "mini", threadId: "meaning" }]);
  const hit = messages[0];
  if (!hit) throw new Error("missing hit");
  await workspace.openSearchResult(hit);
  expect(workspace.getSnapshot().selected).toMatchObject({ hostId: "mini", threadId: "shared" });
  expect(mini.calls.find((call) => call.method === "sessions/locate")?.params).toEqual({ itemKey: "k1" });
  expect(workspace.getSnapshot().reveal).toMatchObject({
    address: { hostId: "mini", threadId: "shared" },
    rowId: "hit",
  });
});

test("Ask an agent starts a new chat that sends the native search prompt", async () => {
  const { workspace, harness } = await setup();
  await workspace.askAgentToSearch(" flaky deploy ");
  const start = harness.calls.find((call) => call.method === "turn/start");
  expect(JSON.stringify(start?.params)).toContain("<search_query>\\nflaky deploy\\n</search_query>");
});

test("a failing cluster/list still lets the host answer keyword search", async () => {
  const { workspace, harnesses } = await setup(["mini"]);
  const mini = harnesses.get("mini");
  if (!mini) throw new Error("missing harness");
  mini.handler = (method) => {
    if (method === "host/info") return { homeDirectory: "/home", conversationSearch: true };
    if (method === "cluster/list") throw new Error("cluster/list is unsupported");
    if (method === "sessions/conversations/search") return { schemaVersion: 1, conversations: [] };
    return undefined;
  };
  workspace.setDrawerQuery("gateway");
  await wait(600);
  expect(mini.calls.some((call) => call.method === "sessions/conversations/search")).toBe(true);
  expect(workspace.getSnapshot().search.status).toMatchObject({
    searching: false,
    unansweredHosts: [],
    unsupportedHosts: [],
  });
});
