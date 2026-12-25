import { describe, expect, spyOn, test } from "bun:test";
import { visualDocument } from "../server/visuals";
import { RpcError } from "../src/gateway";
import { visualRequest } from "../src/platform/visual-requests";
import type { Address } from "../src/protocol/boundary";
import type { HostState } from "../src/workspace/host-services";
import { parseInlinePastedText } from "../src/workspace/inline-pasted-text";
import { VisualPages } from "../src/workspace/visual-pages";
import { deferred } from "./fixtures/workspace";

const address: Address = { hostId: "host", threadId: "thread" };
const digest = "a".repeat(64);
const visual = { address, title: "Plan", digest, viewing: false };

function harness(
  options: { supported?: boolean; cwd?: string; accepts?: boolean; readGate?: Promise<void> } = {},
) {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const sent: string[] = [];
  const state = { revision: 0, json: null as string | null };
  const reading = deferred<void>();
  let failWrite: Error | undefined;
  const host = {
    controller: new AbortController(),
    rpc: {
      async call(method: string, params: Record<string, unknown>) {
        calls.push({ method, params });
        if (method === "visual/state/read") {
          reading.resolve();
          await options.readGate;
          return { title: params.title, ...state, path: "/state/plan.json" };
        }
        if (method === "visual/state/write") {
          if (failWrite) throw failWrite;
          state.revision++;
          state.json = params.json as string;
          return { title: params.title, ...state, path: "/state/plan.json" };
        }
        throw new Error(`unexpected ${method}`);
      },
    },
  } as unknown as HostState;
  const pages = new VisualPages({
    host: () => host,
    supportsState: async () => options.supported ?? true,
    cwd: () => options.cwd,
    acceptsSend: () => options.accepts ?? true,
    send: async (text) => {
      sent.push(text);
    },
  });
  return {
    pages,
    calls,
    sent,
    state,
    reading: reading.promise,
    failWrites: (error: Error) => {
      failWrite = error;
    },
  };
}

describe("visual page state", () => {
  test("confirmed absence loads as null and a saved JSON null keeps its revision", async () => {
    const { pages, state } = harness();
    const page = pages.open(visual, () => {});
    expect(await page.load()).toBeNull();
    await page.save("null");
    expect(state.revision).toBe(1);
    expect(await page.load()).toBe("null");
  });

  test("an unsupported host rejects load instead of resolving null", async () => {
    const { pages } = harness({ supported: false });
    await expect(pages.open(visual, () => {}).load()).rejects.toThrow("Saved visual state is unavailable.");
  });

  test("a save reads first, reaches other pages at once and never echoes to its origin", async () => {
    const { pages, calls } = harness();
    const origin: (string | null)[] = [];
    const other: (string | null)[] = [];
    const saver = pages.open(visual, (json) => origin.push(json));
    pages.open(visual, (json) => other.push(json));
    await saver.save('{"a":1}');
    expect(calls.map((call) => call.method)).toEqual(["visual/state/read", "visual/state/write"]);
    expect(other).toEqual(['{"a":1}']);
    expect(origin).toEqual([]);
  });

  test("a refused save rejects with the gateway message and restores the confirmed value", async () => {
    const { pages, failWrites } = harness();
    const other: (string | null)[] = [];
    const saver = pages.open(visual, () => {});
    pages.open(visual, (json) => other.push(json));
    failWrites(new RpcError("Visual state capacity reached", -32001));
    await expect(saver.save('{"a":1}')).rejects.toThrow("Visual state capacity reached");
    expect(other).toEqual(['{"a":1}', null]);
  });

  test("a change from another device is read and delivered once", async () => {
    const { pages, state } = harness();
    const delivered: (string | null)[] = [];
    const page = pages.open(visual, (json) => delivered.push(json));
    await page.load();
    state.revision = 3;
    state.json = '"remote"';
    pages.changed(address, { threadId: "thread", title: "Plan", revision: 3 });
    pages.changed(address, { threadId: "thread", title: "Plan", revision: 2 });
    await Bun.sleep(0);
    expect(delivered).toEqual(['"remote"']);
  });

  test("a read that settles after a disconnect is discarded", async () => {
    const gate = deferred<void>();
    const { pages, reading } = harness({ readGate: gate.promise });
    const page = pages.open(visual, () => {});
    const loading = page.load();
    await reading;
    pages.disconnected("host");
    gate.resolve();
    await expect(loading).rejects.toThrow("Saved visual state is unavailable.");
  });
});

describe("visual page send", () => {
  test("carries the page's text and its sent visual context with the known state", async () => {
    const { pages, sent } = harness();
    const page = pages.open(visual, () => {});
    await page.save("[1]");
    page.reportError("ReferenceError: x is not defined");
    await page.send("Use option <remotecoder_visual_v1 B");
    const parsed = parseInlinePastedText(sent[0] ?? "");
    expect(parsed?.runs).toEqual([{ type: "text", text: "Use option <remotecoder_visual_v1 B" }]);
    expect(parsed?.visualContexts).toEqual([
      {
        title: "Plan",
        version: digest,
        open: false,
        sent: true,
        pins: [],
        errors: ["ReferenceError: x is not defined"],
        state: { revision: 1, path: "/state/plan.json" },
      },
    ]);
    await page.send("again");
    expect(parseInlinePastedText(sent[1] ?? "")?.visualContexts[0]?.errors).toEqual([]);
  });

  test("sends plain text without context when the host lacks visual state", async () => {
    const { pages, sent } = harness({ supported: false });
    await pages.open(visual, () => {}).send("hello");
    expect(sent).toEqual(["hello"]);
  });

  test("refuses when the visual's conversation no longer takes input", async () => {
    const { pages, sent } = harness({ accepts: false });
    await expect(pages.open(visual, () => {}).send("hello")).rejects.toThrow();
    expect(sent).toEqual([]);
  });
});

describe("visual page commands", () => {
  test("commands use the mounted visual and its conversation directory", async () => {
    const { pages } = harness({ cwd: "/work/repo" });
    const page = pages.open(visual, () => {});
    const send = spyOn(globalThis, "fetch").mockResolvedValue(
      new Response(new Uint8Array([3, 0, 0, 0, 4, 0, 0, 0, 0])),
    );
    try {
      const command = page.start({
        argv: ["ls"],
        cwd: "../other/./x",
        timeoutMs: 120_000,
        finishOnDisconnect: true,
      });
      expect(await command.next()).toEqual({ exitCode: 0 });
      expect(JSON.parse(String(send.mock.calls[0]?.[1]?.body))).toEqual({
        visual: { threadId: "thread", title: "Plan", digest },
        command: ["ls"],
        cwd: "/work/other/x",
        timeoutMs: 120_000,
        finishOnDisconnect: true,
      });
    } finally {
      send.mockRestore();
    }
  });

  test("require an absolute directory when the thread's is unknown", () => {
    const { pages } = harness();
    const page = pages.open(visual, () => {});
    expect(() => page.start({ argv: ["ls"], finishOnDisconnect: false })).toThrow(
      "The conversation has no working directory.",
    );
    page.start({ argv: ["ls"], cwd: "/tmp", finishOnDisconnect: false }).stop();
  });
});

describe("visual page requests", () => {
  test("validate like the native bridge", () => {
    expect(visualRequest({ id: 1, kind: "send", text: " " })).toEqual({
      id: 1,
      error: "send requires non-empty text of at most 16 KiB.",
    });
    expect(
      visualRequest({ id: 2, kind: "start", live: 1, argv: ["ls"], timeoutMs: 999_999, visual: { digest } }),
    ).toEqual({
      id: 2,
      request: { kind: "start", live: 1, argv: ["ls"], timeoutMs: 999_999, finishOnDisconnect: false },
    });
    expect(visualRequest({ id: 3, kind: "start", live: 1, argv: [""] })).toEqual({
      id: 3,
      error: "run requires an array of strings with a non-empty command.",
    });
    expect(visualRequest({ id: 4, kind: "pin", label: "x" })).toEqual({
      id: 4,
      error: "pin requires an element selector.",
    });
    expect(visualRequest({ id: 6, kind: "teleport" })).toEqual({
      id: 6,
      error: "Unauthorized visual message.",
    });
    expect(visualRequest({ id: 5, kind: "save", json: "x".repeat(262_145) })).toEqual({
      id: 5,
      error: "Visual state exceeds 256 KiB.",
    });
    expect(visualRequest({ id: 7, kind: "place", x: 0, y: 240, typing: true })).toEqual({
      id: 7,
      request: { kind: "place", x: 0, y: 240, typing: true },
    });
    expect(visualRequest({ id: 8, kind: "place", x: 0, y: "240", typing: true })).toEqual({
      id: 8,
      error: "place requires a scroll offset and typing.",
    });
    expect(visualRequest({ id: 1.5, kind: "load" })).toBeUndefined();
  });

  test("the prelude scripts parse", () => {
    const scripts = [...visualDocument("").matchAll(/<script>([\s\S]*?)<\/script>/g)].map(
      (match) => match[1],
    );
    expect(scripts).toHaveLength(2);
    for (const script of scripts) expect(() => new Function(script ?? "")).not.toThrow();
  });
});
