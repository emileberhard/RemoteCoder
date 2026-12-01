import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { dictationWAVLimit } from "./dictation-limits";
import { fileSha256 } from "./sha256";
import { BrowserUploadService, prepareUpload, UploadInterrupted, uploadPartBytes } from "./uploads";

function deferred<T>() {
  let resolve: (value: T) => void = () => undefined;
  const promise = new Promise<T>((accept) => {
    resolve = accept;
  });
  return { promise, resolve };
}

describe("shared browser upload ownership", () => {
  let directory: string;
  let upstream: Bun.Server<undefined>;
  let bridge: Bun.Subprocess<"ignore", "pipe", "pipe">;
  let origin: string;
  let cookie: string;
  const received: {
    method: string;
    id: string;
    name: string;
    offset: string | null;
    total: string | null;
    length: string | null;
    digest: string | null;
    authorization: string | null;
  }[] = [];
  const sessions = new Map<
    string,
    { parts: Uint8Array[]; offset: number; stored?: Record<string, unknown> }
  >();
  let drainNext = false;

  beforeAll(async () => {
    directory = await mkdtemp(join(tmpdir(), "remotecoder-browser-uploads-"));
    upstream = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        const id = url.pathname.match(/^\/uploads\/([0-9a-f-]{36})$/)?.[1];
        if (!id) return new Response("Missing fixture route", { status: 404 });
        const name = url.searchParams.get("name") ?? "";
        received.push({
          method: request.method,
          id,
          name,
          offset: request.headers.get("x-remotecoder-upload-offset"),
          total: request.headers.get("x-remotecoder-upload-length"),
          length: request.headers.get("content-length"),
          digest: request.headers.get("x-remotecoder-sha256"),
          authorization: request.headers.get("authorization"),
        });
        const session = sessions.get(id) ?? { parts: [], offset: 0 };
        sessions.set(id, session);
        if (request.method === "GET")
          return Response.json(
            session.stored ? { offset: session.offset, file: session.stored } : { offset: session.offset },
          );
        if (request.method === "DELETE") {
          sessions.delete(id);
          return new Response(null, { status: 204 });
        }
        if (Number(request.headers.get("x-remotecoder-upload-offset")) !== session.offset)
          return Response.json({ error: `the upload continues at byte ${session.offset}` }, { status: 409 });
        const bytes = new Uint8Array(await request.arrayBuffer());
        if (drainNext) {
          drainNext = false;
          return Response.json({ error: "the host is restarting; retry after it is back" }, { status: 503 });
        }
        session.parts.push(bytes);
        session.offset += bytes.byteLength;
        if (session.offset < Number(request.headers.get("x-remotecoder-upload-length")))
          return Response.json({ offset: session.offset });
        const whole = new Uint8Array(await new Blob(session.parts as BlobPart[]).arrayBuffer());
        const path = join(directory, `${id}.bin`);
        await Bun.write(path, whole);
        session.stored = {
          path,
          bytes: name === "corrupt.txt" ? whole.byteLength + 1 : whole.byteLength,
          sha256: new Bun.CryptoHasher("sha256").update(whole).digest("hex"),
        };
        return Response.json(session.stored, { status: 201 });
      },
    });
    const portProbe = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response() });
    const port = portProbe.port;
    await portProbe.stop(true);
    origin = `http://127.0.0.1:${port}`;
    const tokenFile = join(directory, "synthetic-token");
    const configFile = join(directory, "hosts.json");
    await writeFile(tokenFile, "isolated-upload-test-token", { mode: 0o600 });
    await writeFile(
      configFile,
      JSON.stringify([
        {
          id: "upload-host",
          name: "Upload fixture",
          cwd: "/tmp",
          url: `http://127.0.0.1:${upstream.port}`,
          tokenFile,
        },
      ]),
    );
    bridge = Bun.spawn([process.execPath, resolve(import.meta.dir, "../../server/index.ts")], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
      env: {
        ...process.env,
        RC_WEB_CONFIG: configFile,
        RC_WEB_PORT: String(port),
        RC_WEB_BIND: "127.0.0.1",
        RC_WEB_ORIGIN: origin,
        RC_WEB_FIXTURE: "0",
        RC_WEB_ACCESS_KEY_FILE: "",
        RC_WEB_STATIC_DIR: directory,
      },
    });
    const reader = bridge.stdout.getReader();
    const ready = await reader.read();
    reader.releaseLock();
    if (ready.done) throw new Error(await new Response(bridge.stderr).text());
    const session = await fetch(`${origin}/api/session`, { method: "POST", headers: { Origin: origin } });
    cookie = session.headers.get("set-cookie")?.split(";")[0] ?? "";
    if (!cookie) throw new Error("The fixture browser session was not created");
  });

  afterAll(async () => {
    bridge?.kill("SIGTERM");
    if (bridge) await bridge.exited;
    if (upstream) await upstream.stop(true);
    if (directory) await rm(directory, { recursive: true, force: true });
  });

  const throughBridge = (input: RequestInfo | URL, init?: RequestInit) => {
    const path = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    const headers = new Headers(init?.headers);
    headers.set("Origin", origin);
    headers.set("Cookie", cookie);
    return fetch(new URL(path, origin), { ...init, headers });
  };

  test("sends a file larger than one part through the real BFF in offset-addressed parts", async () => {
    const service = new BrowserUploadService("upload-host", { fetch: throughBridge });
    const bytes = new Uint8Array(uploadPartBytes + 3).map((_, index) => index % 251);
    const upload = await prepareUpload(crypto.randomUUID(), new File([bytes], "report ä.bin"));
    const sent: number[] = [];
    try {
      const stored = await service.upload(upload, { progress: ({ confirmed }) => sent.push(confirmed) });
      expect(stored.bytes).toBe(bytes.length);
      expect(stored.sha256).toBe(new Bun.CryptoHasher("sha256").update(bytes).digest("hex"));
      expect(new Uint8Array(await Bun.file(stored.path).arrayBuffer())).toEqual(bytes);
      const puts = received.filter((request) => request.id === upload.id && request.method === "PUT");
      expect(puts.map((request) => [request.offset, request.length])).toEqual([
        ["0", String(uploadPartBytes)],
        [String(uploadPartBytes), "3"],
      ]);
      expect(puts.every((request) => request.name === "report ä.bin")).toBe(true);
      expect(puts.every((request) => request.total === String(bytes.length))).toBe(true);
      expect(puts.every((request) => request.digest === stored.sha256)).toBe(true);
      expect(puts.every((request) => request.authorization === "Bearer isolated-upload-test-token")).toBe(
        true,
      );
      expect(sent).toContain(uploadPartBytes);
    } finally {
      service.dispose();
    }
  });

  test("an interrupted part throws UploadInterrupted and the next attempt continues from the gateway", async () => {
    const service = new BrowserUploadService("upload-host", { fetch: throughBridge });
    const upload = await prepareUpload(crypto.randomUUID(), new File(["abc"], "draining.txt"));
    try {
      drainNext = true;
      await expect(service.upload(upload)).rejects.toBeInstanceOf(UploadInterrupted);
      const stored = await service.upload(upload);
      expect(await Bun.file(stored.path).text()).toBe("abc");
      expect(await service.upload(upload)).toEqual(stored);
      await service.discard(upload.id);
      expect(sessions.has(upload.id)).toBe(false);
    } finally {
      service.dispose();
    }
  });

  test("a partial that already holds every byte is named with an empty final part", async () => {
    const service = new BrowserUploadService("upload-host", { fetch: throughBridge });
    const upload = await prepareUpload(crypto.randomUUID(), new File(["abc"], "crashed.txt"));
    sessions.set(upload.id, { parts: [new TextEncoder().encode("abc")], offset: 3 });
    try {
      const stored = await service.upload(upload);
      expect(await Bun.file(stored.path).text()).toBe("abc");
      const puts = received.filter((request) => request.id === upload.id && request.method === "PUT");
      expect(puts.map((request) => [request.offset, request.length])).toEqual([["3", "0"]]);
    } finally {
      service.dispose();
    }
  });

  test("rejects a successful HTTP upload whose stored byte count differs", async () => {
    const service = new BrowserUploadService("upload-host", { fetch: throughBridge });
    try {
      const upload = await prepareUpload(crypto.randomUUID(), new File(["abc"], "corrupt.txt"));
      await expect(service.upload(upload)).rejects.toThrow("different file");
    } finally {
      service.dispose();
    }
  });

  test("a gateway without resumable uploads asks for an update", async () => {
    const service = new BrowserUploadService("upload-host", {
      fetch: async () => new Response("Not Found", { status: 404 }),
    });
    const upload = await prepareUpload(crypto.randomUUID(), new File(["abc"], "old.txt"));
    await expect(service.upload(upload)).rejects.toThrow("Update this host's gateway to upload files.");
    service.dispose();
  });

  test("retirement aborts the HTTP owner and rejects a late accepted upload", async () => {
    const reply = deferred<Response>();
    const started = deferred<AbortSignal>();
    const service = new BrowserUploadService("upload-host", {
      fetch: async (_input, init) => {
        if (init?.method === "GET") return Response.json({ offset: 0 });
        if (!init?.signal) throw new Error("Missing upload cancellation owner");
        started.resolve(init.signal);
        return reply.promise;
      },
    });
    const upload = await prepareUpload(crypto.randomUUID(), new File(["abc"], "late.txt"));
    const operation = service.upload(upload);
    const signal = await started.promise;
    service.dispose();
    expect(signal.aborted).toBe(true);
    reply.resolve(Response.json({ path: "/tmp/late.txt", bytes: 3, sha256: upload.sha256 }, { status: 201 }));
    await expect(operation).rejects.toThrow("abort");
  });

  test("the streaming digest matches WebCrypto across slice and block boundaries", async () => {
    for (const size of [1, 55, 56, 64, 65, 4 * 1024 * 1024 + 7]) {
      const bytes = new Uint8Array(size).map((_, index) => (index * 31) % 256);
      const expected = [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))]
        .map((value) => value.toString(16).padStart(2, "0"))
        .join("");
      expect(await fileSha256(new Blob([bytes]))).toBe(expected);
    }
  });

  test("dictation bounds the WAV before reading it", async () => {
    let read = false;
    class RecordingFile extends File {
      constructor(private readonly claimedSize: number) {
        super([], "dictation.wav");
      }
      override get size() {
        return this.claimedSize;
      }
      override slice(): Blob {
        read = true;
        throw new Error("read admitted");
      }
    }
    const service = new BrowserUploadService("upload-host");
    await expect(service.uploadDictation(new RecordingFile(dictationWAVLimit + 1))).rejects.toThrow(
      "Dictation upload",
    );
    expect(read).toBe(false);
    await expect(service.uploadDictation(new RecordingFile(dictationWAVLimit))).rejects.toThrow(
      "read admitted",
    );
    expect(read).toBe(true);
    service.dispose();
  });
});
