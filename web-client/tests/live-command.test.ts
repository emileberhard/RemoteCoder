import { afterEach, expect, jest, test } from "bun:test";
import { LiveCommand } from "../src/platform/live-command";

const originalFetch = globalThis.fetch;
afterEach(() => {
  globalThis.fetch = originalFetch;
  jest.useRealTimers();
});

const request = {
  visual: { threadId: "chat", title: "Test", digest: "a".repeat(64) },
  command: ["log"],
  finishOnDisconnect: false,
  cwd: "/work",
};
const frame = (kind: number, payload: readonly number[]) => [kind, 0, 0, 0, payload.length, ...payload];

function answer(respond: (init: RequestInit) => Response) {
  const calls: { url: string; init: RequestInit }[] = [];
  globalThis.fetch = (async (url: string, init: RequestInit) => {
    calls.push({ url, init });
    return respond(init);
  }) as unknown as typeof fetch;
  return calls;
}

test("frames split across chunks arrive in order until the exit code", async () => {
  const bytes = [
    ...frame(0, []),
    ...frame(1, [104, 105]),
    ...frame(2, [33]),
    ...frame(3, [0xff, 0xff, 0xff, 0xfe]),
  ];
  const calls = answer(
    () =>
      new Response(
        new ReadableStream({
          start(controller) {
            for (const [from, to] of [
              [0, 7],
              [7, 13],
              [13, bytes.length],
            ])
              controller.enqueue(new Uint8Array(bytes.slice(from, to)));
            controller.close();
          },
        }),
      ),
  );
  const command = new LiveCommand("a host", request);
  expect(await command.next()).toEqual({ stream: "stdout", data: new Uint8Array([104, 105]) });
  expect(await command.next()).toEqual({ stream: "stderr", data: new Uint8Array([33]) });
  expect(await command.next()).toEqual({ exitCode: -2 });
  expect(calls[0]?.url).toBe("/api/hosts/a%20host/commands/live");
  expect(JSON.parse(String(calls[0]?.init.body))).toEqual(request);
});

test("stopping ends a pending read, closes the request and frees its place", async () => {
  const calls = answer(
    ({ signal }) =>
      new Response(
        new ReadableStream({
          start(controller) {
            signal?.addEventListener("abort", () => controller.error(signal.reason));
          },
        }),
      ),
  );
  const commands = Array.from({ length: 4 }, () => new LiveCommand("host", request));
  expect(() => new LiveCommand("host", request)).toThrow("This tab already has four live commands running.");
  const pending = commands[0]?.next();
  await Bun.sleep(0);
  for (const command of commands) command.stop();
  expect(await pending).toEqual({ stopped: true });
  expect(calls[0]?.init.signal?.aborted).toBe(true);
  new LiveCommand("host", request).stop();
});

test("a silent host ends the command, but a page that pauses reading does not", async () => {
  jest.useFakeTimers();
  answer(
    ({ signal }) =>
      new Response(
        new ReadableStream({
          start(controller) {
            controller.enqueue(new Uint8Array(frame(1, [104])));
            signal?.addEventListener("abort", () => controller.error(signal.reason));
          },
        }),
      ),
  );
  const command = new LiveCommand("host", request);
  expect(await command.next()).toEqual({ stream: "stdout", data: new Uint8Array([104]) });
  jest.advanceTimersByTime(120_000);
  const pending = command.next();
  jest.advanceTimersByTime(30_000);
  await expect(pending).rejects.toThrow("The connection to the host was lost.");
});

test("an older gateway and a refused command explain themselves", async () => {
  answer(() => new Response("", { status: 404 }));
  await expect(new LiveCommand("host", request).next()).rejects.toThrow("newer RemoteCoder");
  answer(() => Response.json({ error: "The host is restarting." }, { status: 503 }));
  await expect(new LiveCommand("host", request).next()).rejects.toThrow("The host is restarting.");
});
