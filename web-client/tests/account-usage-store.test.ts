import { expect, jest, test } from "bun:test";
import { BridgeHttpError } from "../src/gateway";
import {
  AccountUsageStore,
  automaticMarks,
  namedAccountUsage,
  parseClaudeUsageDirectory,
  parseCodexUsageDirectory,
} from "../src/workspace/account-usage-store";
import { HostServices, type RpcFactory } from "../src/workspace/host-services";
import { conversationRouteSelection } from "../src/workspace/router-routes";
import { deferred, Harness, host } from "./fixtures/workspace";

const now = 2_000_000;
const enrollment = "8dc8844a-15b0-4117-9c52-f61246c8012a";
const window = (durationMinutes: number, usedPercent: number, extras = {}) => ({
  id: String(durationMinutes),
  label: "Limit",
  durationMinutes,
  usedPercent,
  resetsAt: now + 10_800,
  model: null,
  ...extras,
});
const account = (extras = {}) => ({
  id: "default-codex",
  provider: "codex",
  generation: 0,
  isDefault: true,
  label: "Subscription",
  enabled: true,
  state: "ready",
  stale: false,
  identity: { key: "shared-identity", email: "person@example.test" },
  observedAt: now,
  windows: [window(10080, 20), window(300, 70)],
  ...extras,
});
const directory = (...accounts: unknown[]) => ({
  schemaVersion: 2,
  refreshing: false,
  accounts,
  retiredClaudeAccountIds: [],
});
const router = (extras = {}) => ({
  automatic: "first",
  preference: null,
  accounts: ["first", "second"].map((id) => ({
    id,
    label: id,
    plan: "max",
    shared: false,
    credential: "ready",
    availability: "available",
    observedAt: now,
    windows: [window(10080, 42), window(300, 70)],
  })),
  ...extras,
});
function hosts(ids = ["mini"], reader?: (hostId: string) => Promise<unknown>, rpc?: RpcFactory) {
  const services = new HostServices(rpc, reader, {
    event() {},
    disconnected() {},
    async restore() {},
    retiring() {},
    canRetire: () => true,
    selectedTarget: () => undefined,
    protectedAddresses: () => [],
    syncPreferences() {},
    catalogReady() {},
    publish() {},
    report() {},
  });
  services.configure(ids.map(host));
  return services;
}

test("native weekly and projected five-hour rings keep model limits separate", async () => {
  const services = hosts();
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async () =>
      directory(
        account({
          windows: [window(10080, 99, { id: "fable", model: "Fable" }), window(10080, 20), window(300, 70)],
        }),
      ),
  );
  await store.refresh("codex");
  const usage = store.snapshot(now, { hostId: "mini" }).codex;
  expect(usage.weekly?.remainingPercent).toBe(80);
  const fable = usage.account?.rows.find((row) => row.model === "Fable");
  expect([fable?.kind, fable?.title, fable?.remainingPercent]).toEqual(["other", "Limit", 1]);
  expect(usage.innerRing?.remainingPercent).toBe(30);
  expect(usage.innerRing?.runOutWarning?.leadSeconds).toBeCloseTo(7714.285714);
  expect(usage.innerRing?.runOutWarning?.severity).toBe(1);
  expect(store.snapshot(now + 10_800, { hostId: "mini" }).codex.innerRing).toBeUndefined();
  store.dispose();
  services.dispose();
});

test("five-hour usage alone and model-specific weekly limits never invent an overall weekly allowance", async () => {
  const services = hosts();
  for (const used of [0, 40, 70, 100]) {
    const store = new AccountUsageStore(
      () => services.snapshot,
      () => {},
      async () =>
        directory(account({ windows: [window(300, used), window(10080, 50, { model: "model-only" })] })),
    );
    await store.refresh("codex");
    const usage = store.snapshot(now, { hostId: "mini" }).codex;
    expect(usage.weekly).toBeUndefined();
    expect(usage.fiveHour?.remainingPercent).toBe(100 - used);
    expect(Boolean(usage.innerRing)).toBe(used > 40);
    store.dispose();
  }
  services.dispose();
});

test("verified identities deduplicate across hosts while selection preserves exact enrollment generation", async () => {
  const services = hosts(["mini", "book"]);
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path) =>
      directory(
        account({
          observedAt: path.includes("book") ? now + 1 : now,
          windows: [window(10080, path.includes("book") ? 60 : 20)],
        }),
        account({
          id: enrollment,
          isDefault: false,
          generation: 3,
          identity: { key: "other" },
          windows: [window(10080, 90)],
        }),
      ),
  );
  await store.refresh("codex");
  const usage = store.snapshot(now, { hostId: "mini" }).codex;
  expect(usage.accounts).toHaveLength(2);
  expect(usage.weekly?.remainingPercent).toBe(40);
  expect(usage.account?.targets).toHaveLength(2);
  expect(
    store.snapshot(now, { hostId: "mini", enrollment: { accountId: enrollment, generation: 3 } }).codex.weekly
      ?.remainingPercent,
  ).toBe(10);
  expect(
    store.snapshot(now, { hostId: "mini", enrollment: { accountId: enrollment, generation: 2 } }).codex
      .account,
  ).toBeUndefined();
  expect(store.snapshot(now, { hostId: "unknown" }).codex.account).toBeUndefined();
  store.dispose();
  services.dispose();
});

test("unknown usage stays absent and failed refresh retains stale observations", async () => {
  const services = hosts();
  let fail = false;
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async () => {
      if (fail) throw new Error("offline");
      return directory(account({ windows: [window(10080, 100)] }));
    },
  );
  expect(store.snapshot(now, { hostId: "mini" }).codex.weekly).toBeUndefined();
  await store.refresh("codex");
  expect(store.snapshot(now, { hostId: "mini" }).codex.weekly?.remainingPercent).toBe(0);
  fail = true;
  await store.refresh("codex");
  const failed = store.snapshot(now, { hostId: "mini" }).codex;
  expect(failed.error).toContain("offline");
  expect(failed.account?.notice).toContain("offline · Last checked");
  expect(failed.weekly?.remainingPercent).toBe(0);
  expect(failed.weekly?.stale).toBe(true);
  store.dispose();
  services.dispose();
});

test("Codex inventory adds unhosted subscriptions only once and keeps the host binding", async () => {
  const services = hosts();
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path) =>
      path.includes("claude/accounts")
        ? router({ codexAccounts: router().accounts })
        : directory(
            account({ identity: { key: "work", workspace: "first", email: "primary@example.test" } }),
          ),
  );
  await store.refresh("codex");
  await store.refresh("claude", false);
  const usage = store.snapshot(now, { hostId: "mini" }).codex;
  expect(usage.accounts.map((a) => a.title)).toEqual(["primary@example.test", "second"]);
  expect(usage.account?.title).toBe("primary@example.test");
  expect(usage.accounts[1]?.redeemable).toBe(false);
  expect(usage.automatic).toBeUndefined();
  store.dispose();
  services.dispose();
});
test("one scoped refresh checks hosted and unhosted managed logins after a pending cached read", async () => {
  const services = hosts(["mini", "book", "linux"]);
  const pending = deferred<unknown>();
  const calls: string[] = [];
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      if (path.endsWith("claude/accounts")) return pending.promise;
      if (path.endsWith("claude/accounts/refresh")) {
        const scope = JSON.parse(String(init?.body)).scope;
        calls.push(scope);
        if (calls.length === 6)
          return router({ automatic: "second", codexInventoryError: "Codex unavailable" });
        return router({
          codexAccounts: router().accounts.map((row) => ({
            ...row,
            plan: "pro",
            usageError: scope === "all" && row.id === "second" ? "Refresh failed" : undefined,
          })),
        });
      }
      calls.push("host");
      return {
        ...directory(
          account({ identity: { key: "verified", workspace: "first", email: "one@example.test" } }),
        ),
        managedCodex: true,
      };
    },
  );
  await store.refresh("codex", false);
  const old = store.refresh("claude", false);
  const tap = store.refresh("codex");
  pending.resolve(router({ codexAccounts: router().accounts }));
  await Promise.all([old, tap]);
  const usage = store.snapshot(now, { hostId: "mini" }).codex;
  expect(usage.account?.targets).toHaveLength(3);
  expect(usage.weekly?.remainingPercent).toBe(58);
  expect(usage.accounts.map((a) => [a.plan, a.redeemable])).toEqual([
    ["pro", true],
    ["pro", false],
  ]);
  await store.refresh("all");
  const refreshed = store.snapshot(now, { hostId: "mini" }).codex;
  expect(refreshed.accounts[1]?.notice).toContain("Refresh failed · Last checked");
  expect(refreshed.weekly?.stale).toBe(false);
  expect(calls).toEqual(["host", "host", "host", "codex", "all"]);
  await store.refresh("all");
  const partial = store.snapshot(now, { hostId: "mini" });
  expect(partial.claude.automatic).toBe("second");
  expect(partial.codex.accounts[1]?.notice).toContain("Codex unavailable");
  expect(partial.codex.weekly?.stale).toBe(true);
  store.dispose();
  services.dispose();
});

test("the Codex ring follows the router's automatic subscription", async () => {
  const services = hosts();
  let automatic = "second";
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path) =>
      path.includes("claude/accounts")
        ? router({
            codexAccounts: router().accounts.map((entry) => ({
              ...entry,
              windows: [window(10080, entry.id === "first" ? 100 : 45)],
            })),
            codexAutomatic: automatic,
          })
        : directory(
            account({
              identity: { key: "work", workspace: "first", email: "primary@example.test" },
              windows: [window(10080, 100)],
            }),
          ),
  );
  await store.refresh("codex");
  await store.refresh("claude", false);
  const unhosted = store.snapshot(now, { hostId: "mini" }).codex;
  expect(unhosted.account?.title).toBe("second");
  expect(unhosted.automatic).toBe(unhosted.accounts[1]?.id);
  expect(unhosted.weekly?.remainingPercent).toBe(55);
  expect(unhosted.accounts.map((account) => account.rows.map((row) => row.remainingPercent))).toEqual([
    [0],
    [55],
  ]);
  expect(unhosted.accounts.map((account) => automaticMarks(unhosted, account.id))).toEqual([
    [],
    ["Automatic"],
  ]);
  expect(unhosted.accounts[1]?.redeemable).toBe(false);
  automatic = "first";
  await store.refresh("claude", false);
  const hosted = store.snapshot(now + 1, { hostId: "mini" }).codex;
  expect(hosted.account?.title).toBe("primary@example.test");
  expect(hosted.automatic).toBe(hosted.accounts[0]?.id);
  expect(hosted.weekly?.remainingPercent).toBe(0);
  expect(hosted.accounts.map((account) => automaticMarks(hosted, account.id))).toEqual([["Automatic"], []]);
  automatic = "missing";
  await store.refresh("claude", false);
  expect(store.snapshot(now + 2, { hostId: "mini" }).claude.error).toContain("unavailable account");
  store.dispose();
  services.dispose();
});
test("Claude inventories are shared and staleness follows the native 900-second threshold", async () => {
  const services = hosts(["mini", "book"]);
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async () => router(),
  );
  await store.refresh("claude", false);
  const fresh = store.snapshot(now + 900, { hostId: "mini" }).claude;
  expect(fresh.accounts).toHaveLength(2);
  expect(fresh.account?.id).toBe("first");
  expect(fresh.preference).toBeNull();
  expect(fresh.weekly?.remainingPercent).toBe(58);
  expect(fresh.weekly?.stale).toBe(false);
  expect(store.snapshot(now + 901, { hostId: "mini" }).claude.weekly?.stale).toBe(true);
  store.dispose();
  services.dispose();
});

test("Claude model limits keep their own rows and only the overall 7-day window drives Week", async () => {
  const services = hosts();
  const windows = [
    window(10080, 90, { id: "fable-weekly", label: "Fable weekly", model: "fable", observedAt: now - 1000 }),
    window(1440, 10, { id: "daily", label: "Daily" }),
    window(10080, 50, { id: "weekly", label: "Seven days" }),
    window(300, 20, { id: "five-hour", label: "Five hours" }),
  ];
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async () => router({ accounts: router().accounts.map((account) => ({ ...account, windows })) }),
  );
  await store.refresh("claude", false);
  const usage = store.snapshot(now, { hostId: "mini" }).claude;
  expect(usage.weekly?.remainingPercent).toBe(50);
  expect(usage.fiveHour?.remainingPercent).toBe(80);
  expect(usage.account?.rows.map((row) => [row.title, row.kind, row.model, row.stale] as const)).toEqual([
    ["Fable weekly", "other", "fable", true],
    ["Daily", "other", undefined, false],
    ["Weekly", "weekly", undefined, false],
    ["5-hour", "fiveHour", undefined, false],
  ]);
  store.dispose();
  services.dispose();
});

test("Claude per-model automatic routing marks native accounts and rejects inconsistent choices", () => {
  const parsed = parseClaudeUsageDirectory(
    router({
      models: [
        { model: "sonnet", automatic: "first", availableAt: null },
        { model: "fable", automatic: "second", availableAt: null },
        { model: "opus", automatic: null, availableAt: now + 60 },
      ],
    }),
  );
  expect(automaticMarks(parsed, "first")).toEqual(["Others", "Sonnet"]);
  expect(automaticMarks(parsed, "second")).toEqual(["Fable"]);
  const uniform = parseClaudeUsageDirectory(
    router({ models: [{ model: "fable", automatic: "first", availableAt: null }] }),
  );
  expect(automaticMarks(uniform, "first")).toEqual(["Automatic"]);
  expect(automaticMarks(uniform, "second")).toEqual([]);
  expect(parseClaudeUsageDirectory(router()).models).toBeUndefined();
  for (const models of [
    [{ model: "fable", automatic: "retired", availableAt: null }],
    [{ model: "fable", automatic: "first", availableAt: now }],
    [
      { model: "fable", automatic: "first", availableAt: null },
      { model: "fable", automatic: "second", availableAt: null },
    ],
    [{ model: "", automatic: null, availableAt: null }],
  ])
    expect(() => parseClaudeUsageDirectory(router({ models }))).toThrow("model routing");
});

test("uncertain Claude preference writes read back without resubmitting through another host", async () => {
  const services = hosts(["mini", "book"]);
  let preference: string | null = null;
  let writes = 0;
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (_path, init) => {
      if (init?.method === "PUT") {
        writes++;
        preference = JSON.parse(String(init.body)).account;
        throw new Error("acknowledgment lost");
      }
      return router({ preference });
    },
  );
  await store.refresh("claude", false);
  await store.select({ provider: "claude", choice: { kind: "account", id: "second" } });
  expect(store.snapshot(now, undefined).claude.account?.id).toBe("second");
  expect(store.snapshot(now, undefined).claude.error).toBeUndefined();
  expect(writes).toBe(1);
  await store.select({ provider: "claude", choice: { kind: "automatic" } });
  expect(store.snapshot(now, undefined).claude.account?.id).toBe("first");
  expect(writes).toBe(2);
  store.dispose();
  services.dispose();
});

test("retiring and replacing a physical host fences delayed reads and aborts their transport", async () => {
  const services = hosts();
  const delayed = deferred<unknown>();
  let signal: AbortSignal | null | undefined;
  let reads = 0;
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (_path, init) => {
      signal = init?.signal;
      return ++reads === 1 ? delayed.promise : directory(account({ windows: [window(10080, 80)] }));
    },
  );
  const old = store.refresh("codex");
  services.configure([{ ...host("mini"), url: "https://replacement.example" }]);
  store.reconcile();
  expect(signal?.aborted).toBe(true);
  await store.refresh("codex");
  delayed.resolve(directory(account()));
  await old;
  expect(store.snapshot(now, { hostId: "mini" }).codex.weekly?.remainingPercent).toBe(20);
  store.dispose();
  services.dispose();
});

test("malformed usage fails its owning read without presenting zero", async () => {
  const services = hosts();
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async () => directory(account({ windows: [window(10080, Number.NaN)] })),
  );
  await store.refresh("codex");
  const usage = store.snapshot(now, { hostId: "mini" }).codex;
  expect(usage.error).toContain("Invalid account usage");
  expect(usage.weekly).toBeUndefined();
  store.dispose();
  services.dispose();
});

test("foreground refresh owns one 120-second timer, reads both providers, and refreshes immediately after resume", async () => {
  jest.useFakeTimers();
  const services = hosts();
  const paths: string[] = [];
  const claudeMethods: (string | undefined)[] = [];
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      paths.push(path);
      if (path.includes("claude")) {
        claudeMethods.push(init?.method);
        return router();
      }
      return directory(account());
    },
  );
  const settle = async () => {
    for (let index = 0; index < 20; index++) await Promise.resolve();
  };
  try {
    store.startForeground();
    store.startForeground();
    await settle();
    expect(paths).toHaveLength(2);
    expect(jest.getTimerCount()).toBe(1);
    jest.advanceTimersByTime(119_999);
    await settle();
    expect(paths).toHaveLength(2);
    jest.advanceTimersByTime(1);
    await settle();
    expect(paths).toHaveLength(4);
    expect(jest.getTimerCount()).toBe(1);
    store.stopForeground();
    expect(jest.getTimerCount()).toBe(0);
    expect(store.snapshot(now, { hostId: "mini" }).codex.weekly?.remainingPercent).toBe(80);
    jest.advanceTimersByTime(240_000);
    await settle();
    expect(paths).toHaveLength(4);
    store.startForeground();
    await settle();
    expect(paths).toHaveLength(6);
    expect(claudeMethods).toHaveLength(3);
    expect(claudeMethods.every((method) => method === undefined)).toBe(true);
    store.dispose();
    expect(jest.getTimerCount()).toBe(0);
  } finally {
    store.dispose();
    services.dispose();
    jest.useRealTimers();
  }
});

test("foreground stop fences pending samples while explicit background reads remain usable", async () => {
  const services = hosts();
  const delayed = deferred<unknown>();
  const signals: AbortSignal[] = [];
  let delayedReads = true;
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      if (init?.signal) signals.push(init.signal);
      if (delayedReads) return delayed.promise;
      return path.includes("claude")
        ? router({ preference: "second" })
        : directory(account({ windows: [window(10080, 90)] }));
    },
  );
  store.startForeground();
  store.stopForeground();
  expect(signals.every((signal) => signal.aborted)).toBe(true);
  expect(store.snapshot(now, undefined).claude.loading).toBe(false);
  delayedReads = false;
  await Promise.all([store.refresh("codex"), store.refresh("claude", false)]);
  delayed.resolve(directory(account()));
  for (let index = 0; index < 20; index++) await Promise.resolve();
  expect(store.snapshot(now, { hostId: "mini" }).codex.weekly?.remainingPercent).toBe(10);
  expect(store.snapshot(now, undefined).claude.account?.id).toBe("second");
  expect(store.snapshot(now, undefined).claude.error).toBeUndefined();
  store.dispose();
  services.dispose();
});

test("Claude settings use the shared validated inventory and retain uncertain selection readback while hidden", async () => {
  const services = hosts();
  const written = deferred<void>();
  const acknowledgment = deferred<unknown>();
  let preference: string | null = null;
  let writeSignal: AbortSignal | null | undefined;
  let malformed = false;
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      if (path.includes("preference")) {
        writeSignal = init?.signal;
        preference = JSON.parse(String(init?.body)).account;
        written.resolve();
        return acknowledgment.promise;
      }
      if (!path.includes("claude")) return directory(account());
      return router({
        preference,
        ...(malformed
          ? { accounts: router().accounts.map((account) => ({ ...account, shared: "unknown" })) }
          : {}),
      });
    },
  );
  expect(store.snapshot(now, undefined).claude.status).toBe("unread");
  store.startForeground();
  await store.refresh("claude", false);
  const accountState = store.snapshot(now, undefined).claude.account;
  expect(accountState).toMatchObject({ shared: false, credential: "ready", observedAt: now });
  const selection = store.select({ provider: "claude", choice: { kind: "account", id: "second" } });
  await written.promise;
  store.stopForeground();
  expect(writeSignal?.aborted).toBe(false);
  acknowledgment.resolve({ invalid: "lost acknowledgment" });
  await selection;
  expect(store.snapshot(now, undefined).claude).toMatchObject({
    preference: "second",
    status: "ready",
    selecting: false,
  });
  expect(store.snapshot(now, undefined).claude.account?.id).toBe("second");
  malformed = true;
  await store.refresh("claude", false);
  expect(store.snapshot(now, undefined).claude.status).toBe("failed");
  expect(store.snapshot(now, undefined).claude.account?.shared).toBe(false);
  expect(store.snapshot(now, undefined).claude.canSelect).toBe(false);
  store.dispose();
  services.dispose();
});

test("unread usage remains absent and invalid usage or duplicate account identities reject the response", () => {
  const unknown = account({ observedAt: undefined, windows: [], stale: true });
  const parsed = parseCodexUsageDirectory("mini", directory(unknown));
  expect(parsed[0]?.observedAt).toBeUndefined();
  expect(parsed[0]?.windows).toEqual([]);
  expect(() => parseCodexUsageDirectory("mini", directory(unknown, unknown))).toThrow(/Duplicate/);
  expect(() => parseCodexUsageDirectory("mini", directory(account({ windows: [window(300, 101)] })))).toThrow(
    "usage",
  );
});

test("routing requires exact account membership", () => {
  const account = {
    id: "personal",
    label: "Personal",
    plan: "pro",
    shared: false,
    credential: "ready",
    availability: "available",
    windows: [],
  };
  expect(
    parseClaudeUsageDirectory({ automatic: "personal", preference: null, accounts: [account] }).preference,
  ).toBeNull();
  expect(() =>
    parseClaudeUsageDirectory({ automatic: "personal", preference: "retired", accounts: [account] }),
  ).toThrow("unavailable account");
  expect(() =>
    parseClaudeUsageDirectory({ automatic: "retired", preference: null, accounts: [account] }),
  ).toThrow("unavailable account");
});

test("a pull during a cached read verifies a shared upgrade once", async () => {
  const services = hosts(["mini", "book"]);
  const pending = deferred<unknown>();
  const cached = directory(account({ plan: "prolite", windows: [window(10080, 98)] }));
  const requests: string[] = [];
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path) => {
      requests.push(path);
      if (requests.length <= 2) return cached;
      if (path.includes("/mini/") && !path.includes("fresh=true")) throw new Error("offline");
      if (path.endsWith("accounts?fresh=true"))
        return directory(account({ plan: "pro", observedAt: now + 1, windows: [window(10080, 0)] }));
      return pending.promise;
    },
  );
  await store.refresh("codex", false);
  expect(store.snapshot(now, { hostId: "mini" }).codex.weekly?.remainingPercent).toBe(2);
  const initial = store.refresh("codex", false);
  const pull = store.refresh("codex");
  pending.resolve(cached);
  await initial;
  await pull;
  expect(requests.filter((path) => path.endsWith("accounts?fresh=true"))).toHaveLength(1);
  const result = store.snapshot(now + 1, { hostId: "book" }).codex;
  expect(result.account?.plan).toBe("pro");
  expect(result.weekly?.remainingPercent).toBe(100);
  expect(result.error).toBeUndefined();
  store.dispose();
  services.dispose();
});

test("context catalogs and usage acknowledge one document and coalesce refreshes", async () => {
  const pending = deferred<unknown>();
  let reads = 0;
  let fail = false;
  let current: unknown;
  const services = hosts(["mini"], async () => {
    reads++;
    if (fail) throw new Error("offline");
    return current ?? pending.promise;
  });
  const store = services.accountUsage;
  const first = services.refreshAccounts("mini");
  const second = store.refresh("codex", false);
  expect(services.get("mini").accounts.status).toBe("loading");
  pending.resolve(directory(account({ id: enrollment, isDefault: false, generation: 1 })));
  await Promise.all([first, second]);
  expect(reads).toBe(1);
  const catalog = services.get("mini").accounts;
  expect(catalog.status).toBe("ready");
  if (catalog.status !== "ready") throw new Error("Missing acknowledged catalog");
  const usageCatalog = store.readCatalog("mini");
  if (usageCatalog.status !== "ready") throw new Error("Missing usage catalog");
  expect(catalog.value).toBe(usageCatalog.value);
  const target = catalog.value.choices[0]?.target;
  expect(target?.enrollment?.generation).toBe(1);
  expect(store.snapshot(now, target).codex.weekly?.remainingPercent).toBe(80);
  current = directory(
    account({ id: enrollment, isDefault: false, generation: 2, windows: [window(10080, 90)] }),
  );
  await services.refreshAccounts("mini");
  const next = services.get("mini").accounts;
  if (next.status !== "ready") throw new Error("Missing refreshed catalog");
  expect(next.value.choices[0]?.target.enrollment?.generation).toBe(2);
  expect(store.snapshot(now, target).codex.account).toBeUndefined();
  expect(store.snapshot(now, next.value.choices[0]?.target).codex.weekly?.remainingPercent).toBe(10);
  fail = true;
  await services.refreshAccounts("mini");
  expect(services.get("mini").accounts).toEqual({ status: "failed", error: "offline" });
  expect(store.snapshot(now, next.value.choices[0]?.target).codex.weekly).toMatchObject({
    remainingPercent: 10,
    stale: true,
  });
  services.dispose();
  expect(store.readCatalog("mini").status).toBe("unread");
});

test("provider coverage distinguishes unread, empty, loading, and partial host failure", async () => {
  const services = hosts(["mini", "book"]);
  const book = deferred<unknown>();
  let failMini = false;
  let empty = true;
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path) => {
      if (path.includes("book")) return book.promise;
      if (failMini) throw new Error("mini offline");
      return empty ? directory() : directory(account());
    },
  );
  store.reconcile();
  expect(store.snapshot(now, undefined).codex).toMatchObject({
    status: "unread",
    loading: false,
    accounts: [],
  });
  await store.refreshHost("mini");
  expect(store.snapshot(now, undefined).codex.status).toBe("unread");
  const refreshing = store.refreshHost("book");
  expect(store.snapshot(now, undefined).codex).toMatchObject({ status: "loading", loading: true });
  book.resolve(directory());
  await refreshing;
  expect(store.snapshot(now, undefined).codex).toMatchObject({
    status: "ready",
    loading: false,
    accounts: [],
  });
  empty = false;
  await store.refreshHost("mini");
  expect(store.snapshot(now, { hostId: "mini" }).codex.weekly?.remainingPercent).toBe(80);
  failMini = true;
  await store.refreshHost("mini");
  const failed = store.snapshot(now, { hostId: "mini" }).codex;
  expect(failed.status).toBe("failed");
  expect(failed.error).toContain("mini offline");
  expect(failed.weekly).toMatchObject({ remainingPercent: 80, stale: true });
  failMini = false;
  await store.refreshHost("mini");
  expect(store.snapshot(now, { hostId: "mini" }).codex).toMatchObject({ status: "ready", loading: false });
  store.dispose();
  services.dispose();
});

test("claude accounts keep their families and Cyber Verification status", () => {
  const account = {
    id: "personal",
    label: "Personal",
    plan: "max",
    shared: false,
    credential: "ready",
    availability: "available",
    windows: [],
  };
  const directory = parseClaudeUsageDirectory({
    automatic: "personal",
    preference: "personal",
    accounts: [
      { ...account, models: ["mythos", "opus"], cyberVerified: true },
      { ...account, id: "older" },
    ],
  });
  expect(directory.accounts.map((sample) => [sample.models, sample.cyberVerified])).toEqual([
    [["mythos", "opus"], true],
    [undefined, false],
  ]);
});

test("route selections send the router's shapes and Copilot shows its dollar budget", async () => {
  const services = hosts();
  const writes: { path: string; body: unknown }[] = [];
  let state: Record<string, unknown> = {
    route: "subscription",
    codexRoute: "subscription",
    claudeRouteOptions: ["subscription", "anthropic", "copilot"],
    codexRouteOptions: ["subscription", "copilot"],
    copilot: {
      label: "octo",
      plan: "pro",
      availability: "available",
      availableAt: null,
      error: null,
      budget: { limitUsd: 40, spentUsd: 10, remainingUsd: 30, resetsAt: now + 86_400 },
    },
  };
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      if (init?.method === "PUT") {
        const body = JSON.parse(String(init.body));
        writes.push({ path: path.replace(/^\/api\/hosts\/[^/]+\//, ""), body });
        state =
          body.route && path.endsWith("codex/route")
            ? { ...state, codexRoute: body.route }
            : { ...state, route: body.account === "copilot" ? "copilot" : body.route };
      }
      return router(state);
    },
  );
  await store.refresh("claude", false);
  const before = store.snapshot(now, undefined).claude;
  expect(before.choice).toEqual({ kind: "automatic" });
  expect(before.claudeRoutes).toEqual(["anthropic", "copilot"]);
  expect(before.copilot?.rows[0]).toMatchObject({ remainingPercent: 75, valueText: "$30 left" });
  await store.select({ provider: "claude", choice: { kind: "route", route: "copilot" } });
  await store.select({ provider: "claude", choice: { kind: "route", route: "anthropic" } });
  await store.select({ provider: "codex", route: "copilot" });
  expect(writes).toEqual([
    { path: "claude/accounts/preference", body: { account: "copilot" } },
    { path: "claude/accounts/preference", body: { route: "anthropic" } },
    { path: "codex/route", body: { route: "copilot" } },
  ]);
  const after = store.snapshot(now + 1, undefined).claude;
  expect(after).toMatchObject({ choice: { kind: "route", route: "anthropic" }, codexRoute: "copilot" });
  expect(after.error).toBeUndefined();
  await expect(store.select({ provider: "codex", route: "openrouter" })).rejects.toThrow(
    "openrouter unavailable.",
  );
  store.dispose();
  services.dispose();
});

test("a conversation's inference provider is confirmed by the gateway's readback", async () => {
  const services = hosts();
  let routes: Record<string, string> = {};
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (_path, init) => {
      if (init?.method === "PUT") {
        const body = JSON.parse(String(init.body));
        routes = body.route
          ? { ...routes, [body.threadId]: body.route === "copilot" ? "openrouter" : body.route }
          : {};
      }
      return {
        routes,
        route_options: {
          claude: [
            { id: "copilot", name: "Stretch Copilot" },
            { id: "openrouter", name: "OpenRouter" },
          ],
          codex: [],
          gemini: [],
        },
      };
    },
  );
  await store.refreshConversationProviders();
  const [mini] = services.snapshot;
  expect(mini && store.conversationProviders(mini)?.claude).toEqual([
    { id: "copilot", name: "Stretch Copilot" },
    { id: "openrouter", name: "OpenRouter" },
  ]);
  await store.setConversationProvider("mini", "claude_a", "openrouter");
  expect(mini && store.conversationProviders(mini)?.routes).toEqual({ claude_a: "openrouter" });
  await expect(store.setConversationProvider("mini", "claude_a", "copilot")).rejects.toThrow(
    "did not confirm",
  );
  await expect(store.setConversationProvider("mini", "codex-thread", "copilot")).rejects.toThrow(
    "unavailable",
  );
  await store.setConversationProvider("mini", "claude_a", null);
  expect(mini && store.conversationProviders(mini)?.routes).toEqual({});
  store.dispose();
  services.dispose();
});

test("the host's default Gemini route reads from the route document and writes through its proxy", async () => {
  const services = hosts();
  let saved = "auto";
  const writes: unknown[] = [];
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      if (path.endsWith("/antigravity/route") && init?.method === "PUT") {
        const body = JSON.parse(String(init.body));
        writes.push(body);
        saved = body.route;
        return { route: saved };
      }
      if (!path.endsWith("/conversation/provider") || init?.method === "PUT")
        throw new Error("Unexpected route request");
      return {
        routes: {},
        gemini_route: saved,
        route_options: {
          gemini: [
            { id: "auto", name: "Automatic" },
            { id: "subscription", name: "Google AI Pro" },
          ],
        },
      };
    },
  );
  await store.refreshConversationProviders();
  const [mini] = services.snapshot;
  if (!mini) throw new Error("Missing host");
  expect(store.conversationProviders(mini)?.geminiRoute).toBe("auto");
  expect(store.conversationProviders(mini)?.antigravity.map((option) => option.id)).toEqual([
    "auto",
    "subscription",
  ]);
  await store.setGeminiRoute("mini", "subscription");
  expect(writes).toEqual([{ route: "subscription" }]);
  expect(store.conversationProviders(mini)?.geminiRoute).toBe("subscription");
  await expect(store.setGeminiRoute("mini", "vertex")).rejects.toThrow("unavailable");
  expect(writes).toHaveLength(1);
  store.dispose();
  services.dispose();
});

test("dynamic Gemini routes use the advertised RPC and editable budgets use their proxy", async () => {
  const gateway = new Harness(() => {});
  gateway.handler = (method, params) => {
    if (method === "conversation/settings/update") return { status: "applied", route: params.route };
  };
  const services = hosts(["mini"], undefined, () => gateway);
  const mini = services.get("mini");
  services.applyReady(mini, { capabilities: { conversationRoutes: true } });
  let limit = 50;
  let routerOnline = false;
  const threadId = "antigravity_a";
  const subscription = {
    id: "subscription",
    name: "Google AI Pro",
    quota: [window(10080, 25)],
    credits: { remaining_credits: 0, observed_at: now },
  };
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async (path, init) => {
      if (path.endsWith("/accounts/budgets/copilot") && init?.method === "PUT") {
        limit = JSON.parse(String(init.body)).limit_usd;
        return { budget: null };
      }
      if (!path.endsWith("/conversation/provider") || init?.method === "PUT")
        throw new Error("Unexpected route request");
      if (!routerOnline)
        throw new BridgeHttpError(503, {
          error: { code: "router_unavailable", message: "Router unavailable" },
          routes: {},
          route_options: { gemini: [subscription] },
        });
      return {
        routes: { [threadId]: null, claude_pinned: "copilot", codex_pinned: "chatgpt" },
        route_options: {
          codex: [{ id: "chatgpt", name: "ChatGPT subscription" }],
          claude: [{ id: "copilot", name: "Stretch Copilot" }],
          gemini: [
            subscription,
            {
              id: "copilot",
              name: "Stretch Copilot",
              budget: { limit_usd: limit, used_usd: null, resets_at: "2027-01-01T00:00:00Z", editable: true },
            },
          ],
        },
      };
    },
  );
  await store.refreshConversationProviders();
  const cold = store.conversationProviders(mini);
  if (!cold) throw new Error("Missing partial conversation route document");
  expect(conversationRouteSelection(cold, "claude_pinned")).toBeUndefined();
  expect(cold.codex).toEqual([]);
  expect(cold.antigravity.map((option) => option.id)).toEqual(["subscription"]);
  routerOnline = true;
  await store.refreshConversationProviders();
  expect(store.conversationProviders(mini)?.codex).toEqual([{ id: "chatgpt", name: "ChatGPT subscription" }]);
  expect(store.conversationProviders(mini)?.antigravity).toMatchObject([
    { name: "Google AI Pro", quota: [{ usedPercent: 25 }] },
    { name: "Stretch Copilot", budget: { limitUsd: 50, usedUsd: undefined, editable: true } },
  ]);
  await store.setConversationProvider("mini", threadId, "copilot");
  await store.setConversationProvider("mini", threadId, null);
  const writes = gateway.calls.filter((call) => call.method === "conversation/settings/update");
  expect(writes.map((call) => call.params)).toEqual([
    { threadId, route: "copilot" },
    { threadId, route: null },
  ]);
  await store.setMonthlyBudget("mini", "copilot", 62.5);
  expect(store.conversationProviders(mini)?.antigravity[1]?.budget?.limitUsd).toBe(62.5);
  routerOnline = false;
  await store.refreshConversationProviders();
  expect(store.conversationProviders(mini)?.antigravity.map((option) => option.id)).toEqual(["subscription"]);
  const retained = store.conversationProviders(mini);
  if (!retained) throw new Error("Missing conversation route document");
  expect(retained.error).toBe("Router unavailable");
  expect(retained.claude.map((option) => option.name)).toEqual(["Stretch Copilot"]);
  expect(retained.codex.map((option) => option.name)).toEqual(["ChatGPT subscription"]);
  expect(conversationRouteSelection(retained, "claude_pinned")).toBe("copilot");
  expect(conversationRouteSelection(retained, "codex_pinned")).toBe("chatgpt");
  expect(conversationRouteSelection(retained, "codex_default")).toBeNull();
  await store.setConversationProvider("mini", threadId, "subscription");
  store.dispose();
  services.dispose();
});

test("synced nicknames rename the selected Codex account and leave others untouched", async () => {
  const services = hosts();
  const store = new AccountUsageStore(
    () => services.snapshot,
    () => {},
    async () => directory(account()),
  );
  await store.refresh("codex");
  const usage = store.snapshot(now, { hostId: "mini" });
  const id = usage.codex.account?.id ?? "";
  const named = namedAccountUsage(usage, { [id]: "Work", "codex:other": "Ignored" });
  expect(named.codex.account?.title).toBe("Work");
  expect(named.codex.accounts.map((entry) => entry.title)).toEqual(["Work"]);
  expect(namedAccountUsage(usage, { "codex:other": "Ignored" })).toBe(usage);
});
