export type PhotoSource = Readonly<{ hostId: string; cwd: string; path: string; mimeType: string }>;
export type PhotoState =
  | Readonly<{ status: "loading" }>
  | Readonly<{ status: "ready"; url: string; aspect: number }>
  | Readonly<{ status: "failed"; error: string }>;

type Entry = {
  source: PhotoSource;
  state: PhotoState;
  listeners: Map<symbol, () => void>;
  controller?: AbortController;
};
type ObjectURLs = Pick<typeof URL, "createObjectURL" | "revokeObjectURL">;

const loading: PhotoState = { status: "loading" };

export const photoKey = (source: PhotoSource) =>
  JSON.stringify([source.hostId, source.cwd, source.path, source.mimeType]);

export function photoSource(key: string): PhotoSource {
  const [hostId, cwd, path, mimeType] = JSON.parse(key) as [string, string, string, string];
  return { hostId, cwd, path, mimeType };
}

export class PhotoImages {
  private readonly entries = new Map<string, Entry>();
  private readonly waiting: Entry[] = [];
  private active = 0;
  private disposed = false;

  constructor(
    private readonly read: (source: PhotoSource, signal: AbortSignal) => Promise<Blob>,
    private readonly aspect: (url: string, signal: AbortSignal) => Promise<number>,
    private readonly urls: ObjectURLs = URL,
    private readonly concurrency = 4,
  ) {}

  state(source: PhotoSource): PhotoState {
    return this.entries.get(photoKey(source))?.state ?? loading;
  }

  acquire(source: PhotoSource, listener: () => void, priority = false): () => void {
    if (this.disposed) return () => undefined;
    const key = photoKey(source);
    let entry = this.entries.get(key);
    if (!entry) {
      entry = { source, state: loading, listeners: new Map() };
      this.entries.set(key, entry);
      this.enqueue(entry, priority);
    } else if (priority) this.promote(entry);
    const owner = entry;
    const token = Symbol();
    owner.listeners.set(token, listener);
    return () => {
      if (!owner.listeners.delete(token) || owner.listeners.size) return;
      this.evict(key, owner);
    };
  }

  retry(source: PhotoSource) {
    const entry = this.entries.get(photoKey(source));
    if (entry?.state.status !== "failed") return;
    this.update(entry, loading);
    this.enqueue(entry, true);
  }

  dispose() {
    this.disposed = true;
    this.waiting.length = 0;
    for (const [key, entry] of this.entries) this.evict(key, entry);
  }

  private enqueue(entry: Entry, priority: boolean) {
    if (priority) this.waiting.unshift(entry);
    else this.waiting.push(entry);
    this.pump();
  }

  private promote(entry: Entry) {
    const index = this.waiting.indexOf(entry);
    if (index <= 0) return;
    this.waiting.splice(index, 1);
    this.waiting.unshift(entry);
  }

  private evict(key: string, entry: Entry) {
    if (this.entries.get(key) !== entry) return;
    this.entries.delete(key);
    const index = this.waiting.indexOf(entry);
    if (index >= 0) this.waiting.splice(index, 1);
    entry.controller?.abort();
    if (entry.state.status === "ready") this.urls.revokeObjectURL(entry.state.url);
    entry.listeners.clear();
  }

  private pump() {
    while (!this.disposed && this.active < this.concurrency) {
      const entry = this.waiting.shift();
      if (!entry) return;
      void this.load(entry);
    }
  }

  private async load(entry: Entry) {
    const controller = new AbortController();
    entry.controller = controller;
    this.active++;
    let url: string | undefined;
    try {
      const blob = await this.read(entry.source, controller.signal);
      controller.signal.throwIfAborted();
      const mimeType = entry.source.mimeType === "image/*" ? "" : entry.source.mimeType;
      url = this.urls.createObjectURL(
        blob.type.startsWith("image/") ? blob : new Blob([blob], { type: mimeType }),
      );
      const aspect = await this.aspect(url, controller.signal);
      controller.signal.throwIfAborted();
      this.update(entry, { status: "ready", url, aspect });
      url = undefined;
    } catch (error) {
      if (!controller.signal.aborted)
        this.update(entry, {
          status: "failed",
          error: url
            ? "Image could not be displayed"
            : error instanceof Error
              ? error.message
              : "Image unavailable",
        });
    } finally {
      if (url) this.urls.revokeObjectURL(url);
      if (entry.controller === controller) entry.controller = undefined;
      this.active--;
      this.pump();
    }
  }

  private update(entry: Entry, state: PhotoState) {
    entry.state = state;
    for (const listener of [...entry.listeners.values()]) listener();
  }
}

export async function decodedAspect(url: string, signal: AbortSignal) {
  const image = new Image();
  image.decoding = "async";
  const abort = () => image.removeAttribute("src");
  signal.addEventListener("abort", abort, { once: true });
  try {
    image.src = url;
    await image.decode();
  } finally {
    signal.removeEventListener("abort", abort);
  }
  if (!image.naturalWidth || !image.naturalHeight) throw new Error("Image could not be displayed");
  return image.naturalWidth / image.naturalHeight;
}
