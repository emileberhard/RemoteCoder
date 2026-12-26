import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { GatewayConnection, sessionEnded } from "../src/gateway";
import { Workspace } from "../src/workspace/workspace";
import { deferred, Harness, host } from "./fixtures/workspace";

const globals = new Map<string, PropertyDescriptor | undefined>();
const connections: GatewayConnection[] = [];
const nextEventLoop = setImmediate;
let response: ((socket: FakeSocket, method: string, params: Record<string, unknown>) => unknown) | undefined;
let sockets: FakeSocket[];
let requests: string[];
let sent: { id?: string; method?: string; params?: Record<string, unknown> }[];
function install(name: string, value: unknown) {
  if (!globals.has(name)) globals.set(name, Object.getOwnPropertyDescriptor(globalThis, name));
  Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
}
class FakeSocket extends EventTarget {
  static readonly CONNECTING = 0;
  static readonly OPEN = 1;
  static readonly CLOSED = 3;
  readyState = 0;
  constructor(readonly url: URL) {
    super();
    sockets.push(this);
    requests.push("socket");
    queueMicrotask(() => {
      if (this.readyState !== 0) return;
      this.readyState = 1;
      this.dispatchEvent(new Event("open"));
    });
  }
  send(text: string) {
    const value = JSON.parse(text);
    sent.push(value);
    requests.push(value.method ?? "reply");
    if (value.id)
      queueMicrotask(async () => {
        const result = (await response?.(this, value.method, value.params)) ?? {};
        this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ id: value.id, result }) }));
      });
  }
  close(code = 1000, reason = "") {
    this.readyState = 3;
    const event = new Event("close");
    Object.defineProperties(event, { code: { value: code }, reason: { value: reason } });
    this.dispatchEvent(event);
  }
}
beforeEach(() => {
  sockets = [];
  requests = [];
  sent = [];
  response = undefined;
  install("location", new URL("https://bridge.example:8762/"));
  install("WebSocket", FakeSocket);
  install("fetch", async () => {
    requests.push("session");
    return Response.json({ authenticated: true, loginRequired: false });
  });
});
afterEach(() => {
  for (const connection of connections.splice(0)) connection.retire();
  for (const [name, descriptor] of globals) {
    if (descriptor) Object.defineProperty(globalThis, name, descriptor);
    else Reflect.deleteProperty(globalThis, name);
  }
  globals.clear();
});
test("concurrent callers recover the bridge session once before opening the exact enrolled socket", async () => {
  const enrollment = { accountId: "8dc8844a-15b0-4117-9c52-f61246c8012a", generation: 7 };
  const connection = new GatewayConnection(
    "mini",
    () => undefined,
    () => undefined,
    () => undefined,
    enrollment,
  );
  connections.push(connection);
  const first = connection.connect();
  expect(connection.connect()).toBe(first);
  await first;
  expect(requests).toEqual(["session", "socket", "initialize", "initialized", "device/tools/declare"]);
  expect(sockets).toHaveLength(1);
  expect(sockets[0]?.url.href).toBe(
    `wss://bridge.example:8762/api/hosts/mini/ws?accountId=${enrollment.accountId}&accountGeneration=7`,
  );
});
test("a bridge disconnect retries session recovery before creating its replacement socket", async () => {
  jest.useFakeTimers();
  try {
    const restored = deferred<void>();
    const connection = new GatewayConnection(
      "mini",
      () => undefined,
      () => undefined,
      () => restored.resolve(),
    );
    connections.push(connection);
    await connection.connect();
    sockets[0]?.close(1008, "Bridge restarted");
    jest.advanceTimersByTime(999);
    expect(requests.filter((value) => value === "session")).toHaveLength(1);
    jest.advanceTimersByTime(1);
    await restored.promise;
    expect(sockets).toHaveLength(2);
    expect(requests.filter((value) => value === "session")).toHaveLength(2);
    expect(requests.slice(5, 7)).toEqual(["session", "socket"]);
  } finally {
    jest.useRealTimers();
  }
});
test("retirement during session recovery cancels its HTTP owner and fences a late socket", async () => {
  let signal: AbortSignal | undefined;
  let resolve: (value: Response) => void = () => undefined;
  install("fetch", (_path: unknown, options: RequestInit) => {
    signal = options.signal ?? undefined;
    return new Promise<Response>((done) => {
      resolve = done;
    });
  });
  const connection = new GatewayConnection(
    "mini",
    () => undefined,
    () => undefined,
    () => undefined,
  );
  connections.push(connection);
  const opening = connection.connect();
  connection.retire();
  expect(signal?.aborted).toBe(true);
  resolve(Response.json({ authenticated: true, loginRequired: false }));
  await expect(opening).rejects.toMatchObject({ name: "AbortError" });
  expect(sockets).toHaveLength(0);
});
test("an access-key deployment cannot open a socket from an unauthenticated session response", async () => {
  install("fetch", async () => Response.json({ authenticated: false, loginRequired: true }));
  const tab = new EventTarget();
  install("window", tab);
  const lock = jest.fn();
  tab.addEventListener(sessionEnded, lock);
  const statuses: { state: string; error?: string }[] = [];
  const connection = new GatewayConnection(
    "mini",
    () => undefined,
    (state, error) => statuses.push({ state, error }),
    () => undefined,
  );
  connections.push(connection);
  await expect(connection.connect()).rejects.toThrow("sign in");
  expect(lock).toHaveBeenCalledTimes(1);
  expect(sockets).toHaveLength(0);
  expect(statuses.at(-1)).toMatchObject({ state: "disconnected" });
});

test("canceling browser dictation sends its exact RPC id", async () => {
  response = (_socket, method) =>
    method === "dictation/transcribe" ? new Promise<never>(() => undefined) : undefined;
  const connection = new GatewayConnection(
    "mini",
    () => undefined,
    () => undefined,
    () => undefined,
  );
  connections.push(connection);
  await connection.connect();
  const controller = new AbortController();
  const pending = connection.call(
    "dictation/transcribe",
    { path: "/upload", durationMs: 10 },
    { signal: controller.signal },
  );
  await Promise.resolve();
  controller.abort();
  await expect(pending).rejects.toMatchObject({ name: "AbortError" });
  const request = sent.find((message) => message.method === "dictation/transcribe");
  const cancellation = sent.find((message) => message.method === "$/cancelRequest");
  expect(request?.id).toBeDefined();
  expect(cancellation?.params?.id).toBe(request?.id);
});

test("search reads host info once per connection and reruns only for an owner reconnect while visible", async () => {
  jest.useFakeTimers();
  const miniId = "951cf548-266d-44ee-ade4-af5a9a7939ba";
  const linuxId = "77b2ca83-784f-4478-af98-539db1f44523";
  const calls: string[] = [];
  const fallback = new Harness(() => {});
  response = async (socket, method, params) => {
    const name = socket.url.pathname.split("/")[3];
    calls.push(`${name}:${method}`);
    if (method === "host/info")
      return {
        hostId: name === "mini" ? miniId : linuxId,
        conversationSearchOwnerId: miniId,
        conversationSearch: true,
        conversationSearchByMeaning: true,
        homeDirectory: "/home",
      };
    if (method.startsWith("sessions/conversations/search")) return { schemaVersion: 1, conversations: [] };
    return fallback.call(method, params);
  };
  const page = Object.assign(new EventTarget(), { visibilityState: "visible" });
  install("window", new EventTarget());
  install("document", page);
  const workspace = new Workspace();
  const advance = async (ms: number) => {
    jest.advanceTimersByTime(ms);
    await new Promise<void>((resolve) => nextEventLoop(resolve));
  };
  const count = (name: string, method: string) =>
    calls.filter((entry) => entry === `${name}:${method}`).length;
  const keyword = "sessions/conversations/search";
  const meaning = "sessions/conversations/searchByMeaning";
  const socket = (host: string) =>
    sockets.findLast((entry) => entry.url.pathname === `/api/hosts/${host}/ws`);
  try {
    workspace.configureHosts([host("mini"), host("linux")]);
    await advance(0);
    expect(count("mini", "host/info")).toBe(1);
    expect(count("linux", "host/info")).toBe(1);
    workspace.openDrawer("drawer");
    workspace.setDrawerQuery("gateway");
    await advance(600);
    expect(count("mini", keyword)).toBe(1);
    expect(count("mini", meaning)).toBe(1);

    socket("linux")?.close(1008, "Bridge restarted");
    await advance(1000);
    await advance(600);
    expect(sockets.filter((entry) => entry.url.pathname.endsWith("/linux/ws"))).toHaveLength(2);
    expect(count("mini", keyword)).toBe(1);
    expect(count("mini", meaning)).toBe(1);

    page.visibilityState = "hidden";
    page.dispatchEvent(new Event("visibilitychange"));
    page.visibilityState = "visible";
    page.dispatchEvent(new Event("visibilitychange"));
    await advance(600);
    expect(count("mini", keyword)).toBe(1);
    expect(count("mini", meaning)).toBe(1);

    workspace.closeDrawer();
    socket("mini")?.close(1008, "Bridge restarted");
    await advance(1000);
    await advance(600);
    expect(sockets.filter((entry) => entry.url.pathname.endsWith("/mini/ws"))).toHaveLength(2);
    expect(count("mini", keyword)).toBe(1);
    expect(count("mini", meaning)).toBe(1);

    workspace.openDrawer("drawer");
    await advance(600);
    expect(count("mini", keyword)).toBe(1);
    expect(count("mini", meaning)).toBe(1);

    socket("mini")?.close(1008, "Bridge restarted");
    await advance(600);
    expect(count("mini", keyword)).toBe(1);
    await advance(400);
    await advance(600);
    expect(count("mini", keyword)).toBe(2);
    expect(count("mini", meaning)).toBe(2);
    expect(count("linux", keyword)).toBe(0);
  } finally {
    workspace.dispose();
    jest.useRealTimers();
  }
});
