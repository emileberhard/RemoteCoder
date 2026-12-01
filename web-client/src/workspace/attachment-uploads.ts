import {
  type BrowserUploadedFile,
  type BrowserUploadProgress,
  BrowserUploadService,
  type PreparedUpload,
  prepareUpload,
  UploadInterrupted,
} from "../platform/uploads";
import { string } from "../protocol/boundary";
import type { Attachment, ComposerDraftStore } from "./composer-draft-store";
import { failure } from "./load-state";

export type UploadTransport = Readonly<{
  upload(
    hostId: string,
    upload: PreparedUpload,
    options: { signal: AbortSignal; progress: BrowserUploadProgress },
  ): Promise<BrowserUploadedFile>;
  discard(hostId: string, id: string): Promise<void>;
}>;

async function withService<T>(hostId: string, run: (service: BrowserUploadService) => Promise<T>) {
  const service = new BrowserUploadService(hostId);
  try {
    return await run(service);
  } finally {
    service.dispose();
  }
}

export const bridgeUploads: UploadTransport = {
  upload: (hostId, upload, options) => withService(hostId, (service) => service.upload(upload, options)),
  discard: (hostId, id) => withService(hostId, (service) => service.discard(id)),
};

export type UploadState =
  | { status: "waiting" }
  | { status: "uploading"; fraction: number }
  | { status: "paused"; fraction: number }
  | { status: "failed"; error: string };

export type PendingUpload = Readonly<{
  id: string;
  draftKey: string;
  hostId: string;
  name: string;
  bytes: number;
  type: string;
  preview?: string;
  state: UploadState;
}>;

type Entry = PendingUpload & {
  file: File;
  prepared?: PreparedUpload;
  controller?: AbortController;
  started?: boolean;
  backoffs: number;
  confirmed: number;
  timer?: ReturnType<typeof setTimeout>;
};

const concurrentUploads = 4;
const timedRetriesWithoutProgress = 6;
const backoff = (attempts: number) =>
  Math.min(60, 2 ** Math.min(attempts, 6)) * (0.75 + Math.random() * 0.5) * 1000;

export class AttachmentUploads {
  private entries: Entry[] = [];
  private readonly wakeAll = () => {
    if (typeof document === "undefined" || document.visibilityState !== "hidden") this.wake();
  };

  constructor(
    private readonly drafts: ComposerDraftStore,
    private readonly transport: UploadTransport,
    private readonly publish: (live?: boolean) => void,
  ) {
    if (typeof window === "undefined") return;
    window.addEventListener("online", this.wakeAll);
    document.addEventListener("visibilitychange", this.wakeAll);
  }

  pending(draftKey: string): readonly PendingUpload[] {
    return this.entries.filter((entry) => entry.draftKey === draftKey);
  }
  add(draftKey: string, hostId: string, files: readonly File[]) {
    if (!files.length) return;
    if (files.some((file) => !file.size)) throw new Error("Empty files can't be uploaded");
    for (const file of files)
      this.entries.push({
        id: crypto.randomUUID(),
        draftKey,
        hostId,
        name: file.name,
        bytes: file.size,
        type: file.type,
        file,
        ...(file.type.startsWith("image/") && typeof URL.createObjectURL === "function"
          ? { preview: URL.createObjectURL(file) }
          : {}),
        state: { status: "waiting" },
        backoffs: 0,
        confirmed: 0,
      });
    this.pump();
    this.publish();
  }
  retry(id: string) {
    const entry = this.entries.find((candidate) => candidate.id === id);
    if (entry?.state.status !== "failed" && entry?.state.status !== "paused") return;
    clearTimeout(entry.timer);
    this.replace(entry, { state: { status: "waiting" }, timer: undefined, backoffs: 0 });
    this.pump();
    this.publish();
  }
  wake(hostId?: string) {
    let woke = false;
    for (const entry of this.entries) {
      if (entry.state.status !== "paused" || (hostId !== undefined && entry.hostId !== hostId)) continue;
      clearTimeout(entry.timer);
      this.replace(entry, { state: { status: "waiting" }, timer: undefined });
      woke = true;
    }
    if (!woke) return;
    this.pump();
    this.publish();
  }
  remove(id: string) {
    const entry = this.entries.find((candidate) => candidate.id === id);
    if (!entry) return;
    this.abandon(entry);
    this.pump();
    this.publish();
  }
  removeDraft(draftKey: string) {
    const entries = this.entries.filter((entry) => entry.draftKey === draftKey);
    if (!entries.length) return;
    for (const entry of entries) this.abandon(entry);
    this.pump();
    this.publish();
  }
  dispose() {
    for (const entry of [...this.entries]) this.discard(entry);
    if (typeof window === "undefined") return;
    window.removeEventListener("online", this.wakeAll);
    document.removeEventListener("visibilitychange", this.wakeAll);
  }

  private abandon(entry: Entry) {
    this.discard(entry);
    if (entry.started) void this.transport.discard(entry.hostId, entry.id).catch(() => undefined);
  }
  private discard(entry: Entry) {
    entry.controller?.abort();
    clearTimeout(entry.timer);
    if (entry.preview) URL.revokeObjectURL(entry.preview);
    this.entries = this.entries.filter((candidate) => candidate.id !== entry.id);
  }
  private replace(entry: Entry, change: Partial<Entry>) {
    const index = this.entries.findIndex((candidate) => candidate.id === entry.id);
    if (index < 0) return undefined;
    const next = { ...this.entries[index], ...change } as Entry;
    this.entries = this.entries.with(index, next);
    return next;
  }
  private current(id: string, controller: AbortController) {
    const entry = this.entries.find((candidate) => candidate.id === id);
    return entry?.controller === controller ? entry : undefined;
  }
  private fraction(entry: Entry) {
    return entry.state.status === "uploading" || entry.state.status === "paused" ? entry.state.fraction : 0;
  }
  private pump() {
    let active = this.entries.filter((entry) => entry.state.status === "uploading").length;
    for (const entry of this.entries) {
      if (active >= concurrentUploads) return;
      if (entry.state.status !== "waiting") continue;
      active += 1;
      void this.run(entry);
    }
  }
  private async run(waiting: Entry) {
    const controller = new AbortController();
    const entry = this.replace(waiting, {
      controller,
      state: { status: "uploading", fraction: this.fraction(waiting) },
    });
    if (!entry) return;
    try {
      const prepared = entry.prepared ?? (await prepareUpload(entry.id, entry.file, controller.signal));
      const preparing = this.current(entry.id, controller);
      if (!preparing) return;
      this.replace(preparing, { prepared, started: true });
      const result = await this.transport.upload(entry.hostId, prepared, {
        signal: controller.signal,
        progress: ({ confirmed, sent }) => {
          const current = this.current(entry.id, controller);
          if (!current) return;
          this.replace(current, {
            state: { status: "uploading", fraction: Math.min(sent / entry.bytes, 0.99) },
            ...(confirmed > current.confirmed ? { confirmed, backoffs: 0 } : {}),
          });
          this.publish(true);
        },
      });
      const current = this.current(entry.id, controller);
      if (!current) return;
      const draft = this.drafts.snapshot.get(entry.draftKey);
      if (!draft) throw new Error("The attachment's original draft is unavailable");
      const attachment: Attachment = {
        id: entry.id,
        name: entry.name,
        bytes: entry.bytes,
        type: entry.type,
        path: string(result.path),
        sha256: result.sha256,
      };
      this.drafts.update({ attachments: [...draft.attachments, attachment] }, entry.draftKey);
      this.discard(current);
    } catch (error) {
      const current = this.current(entry.id, controller);
      if (current && error instanceof UploadInterrupted) this.pause(current);
      else if (current)
        this.replace(current, { controller: undefined, state: { status: "failed", error: failure(error) } });
    }
    this.pump();
    this.publish();
  }
  private pause(entry: Entry) {
    const backoffs = entry.backoffs + 1;
    const paused = this.replace(entry, {
      controller: undefined,
      backoffs,
      state: { status: "paused", fraction: this.fraction(entry) },
    });
    if (!paused || backoffs > timedRetriesWithoutProgress) return;
    const timer = setTimeout(() => {
      const due = this.entries.find((candidate) => candidate.id === entry.id);
      if (due?.state.status !== "paused" || due.timer !== timer) return;
      this.replace(due, { state: { status: "waiting" }, timer: undefined });
      this.pump();
      this.publish();
    }, backoff(backoffs));
    this.replace(paused, { timer });
  }
}
