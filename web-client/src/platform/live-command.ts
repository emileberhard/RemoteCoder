export type LiveCommandRequest = Readonly<{
  visual: { threadId: string; title: string; digest: string };
  command: readonly string[];
  cwd: string;
  timeoutMs?: number;
  finishOnDisconnect: boolean;
}>;
export type LiveCommandEvent = Readonly<
  { stream: "stdout" | "stderr"; data: Uint8Array<ArrayBuffer> } | { exitCode: number } | { stopped: true }
>;

const headerBytes = 5;
const lastKind = 4;
const unreadable = "The host sent an unreadable command stream.";
const silenceLimit = 30_000;
const maximumRunning = 4;
const running = new Set<LiveCommand>();

export class LiveCommand {
  private readonly controller = new AbortController();
  private reader?: ReadableStreamDefaultReader<Uint8Array>;
  private buffered: Uint8Array = new Uint8Array();
  private silent = false;

  constructor(
    private readonly hostId: string,
    private readonly request: LiveCommandRequest,
  ) {
    if (running.size >= maximumRunning) throw new Error("This tab already has four live commands running.");
    running.add(this);
  }

  async next(): Promise<LiveCommandEvent> {
    try {
      if (this.controller.signal.aborted) return { stopped: true };
      for (;;) {
        const { kind, payload } = await this.frame();
        if (kind === 0) continue;
        if (kind === 1 || kind === 2) return { stream: kind === 1 ? "stdout" : "stderr", data: payload };
        if (kind === 3) {
          this.stop();
          return { exitCode: new DataView(payload.buffer).getInt32(0) };
        }
        throw new Error(new TextDecoder().decode(payload));
      }
    } catch (error) {
      if (this.silent) throw new Error("The connection to the host was lost.");
      if (this.controller.signal.aborted) return { stopped: true };
      this.stop();
      throw error;
    }
  }

  stop(): void {
    running.delete(this);
    this.controller.abort();
  }

  private async frame() {
    const silence = setTimeout(() => {
      this.silent = true;
      this.stop();
    }, silenceLimit);
    try {
      this.reader ??= await this.open();
      const header = await this.take(headerBytes);
      const kind = header[0];
      if (kind === undefined || kind > lastKind) throw new Error(unreadable);
      return { kind, payload: await this.take(new DataView(header.buffer).getUint32(1)) };
    } finally {
      clearTimeout(silence);
    }
  }

  private async open() {
    const response = await fetch(`/api/hosts/${encodeURIComponent(this.hostId)}/commands/live`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(this.request),
      signal: this.controller.signal,
    });
    if (response.ok && response.body) return response.body.getReader();
    if (response.status === 404) throw new Error("Live commands need a newer RemoteCoder on this host.");
    const refusal: unknown = await response.json().catch(() => undefined);
    const reason =
      refusal && typeof refusal === "object" ? (refusal as { error?: unknown }).error : undefined;
    throw new Error(typeof reason === "string" ? reason : "The host refused the command.");
  }

  private async take(count: number): Promise<Uint8Array<ArrayBuffer>> {
    const taken = new Uint8Array(count);
    let length = 0;
    for (;;) {
      const part = this.buffered.subarray(0, count - length);
      taken.set(part, length);
      length += part.byteLength;
      this.buffered = this.buffered.subarray(part.byteLength);
      if (length === count) return taken;
      const chunk = await this.reader?.read();
      if (!chunk?.value) throw new Error("The connection to the command ended.");
      this.buffered = chunk.value;
    }
  }
}
