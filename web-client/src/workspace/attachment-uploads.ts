import {
  type BrowserUploadedFile,
  type BrowserUploadProgress,
  BrowserUploadService,
  browserUploadLimit,
} from "../platform/uploads";
import { string } from "../protocol/boundary";
import type { Attachment, ComposerDraftStore } from "./composer-draft-store";
import { failure } from "./load-state";

export type UploadFile = (
  hostId: string,
  file: File,
  options: { signal: AbortSignal; progress: BrowserUploadProgress },
) => Promise<BrowserUploadedFile>;

export const uploadThroughBridge: UploadFile = async (hostId, file, options) => {
  const service = new BrowserUploadService(hostId);
  try {
    return await service.upload(file, options);
  } finally {
    service.dispose();
  }
};

export type UploadState =
  | { status: "waiting" }
  | { status: "uploading"; fraction: number }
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

type Entry = PendingUpload & { file: File; controller?: AbortController };

export const maximumAttachments = 8;
const concurrentUploads = 4;

export class AttachmentUploads {
  private entries: Entry[] = [];

  constructor(
    private readonly drafts: ComposerDraftStore,
    private readonly upload: UploadFile,
    private readonly publish: (live?: boolean) => void,
  ) {}

  pending(draftKey: string): readonly PendingUpload[] {
    return this.entries.filter((entry) => entry.draftKey === draftKey);
  }
  add(draftKey: string, hostId: string, files: readonly File[]) {
    if (!files.length) return;
    const attached = this.drafts.snapshot.get(draftKey)?.attachments.length ?? 0;
    if (attached + this.pending(draftKey).length + files.length > maximumAttachments)
      throw new Error("Attach up to eight files per message");
    for (const file of files)
      if (!file.size || file.size > browserUploadLimit)
        throw new Error("Each attachment must be between 1 byte and 50 MiB");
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
      });
    this.pump();
    this.publish();
  }
  retry(id: string) {
    const entry = this.entries.find((candidate) => candidate.id === id);
    if (entry?.state.status !== "failed") return;
    this.replace(entry, { state: { status: "waiting" } });
    this.pump();
    this.publish();
  }
  remove(id: string) {
    const entry = this.entries.find((candidate) => candidate.id === id);
    if (!entry) return;
    this.discard(entry);
    this.pump();
    this.publish();
  }
  dispose() {
    for (const entry of [...this.entries]) this.discard(entry);
  }

  private discard(entry: Entry) {
    entry.controller?.abort();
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
    const entry = this.replace(waiting, { controller, state: { status: "uploading", fraction: 0 } });
    if (!entry) return;
    try {
      const result = await this.upload(entry.hostId, entry.file, {
        signal: controller.signal,
        progress: (sent) => {
          const current = this.current(entry.id, controller);
          if (!current) return;
          this.replace(current, { state: { status: "uploading", fraction: Math.min(sent, 0.99) } });
          this.publish(true);
        },
      });
      const current = this.current(entry.id, controller);
      if (!current) return;
      const draft = this.drafts.snapshot.get(entry.draftKey);
      if (!draft) throw new Error("The attachment's original draft is unavailable");
      if (draft.attachments.length >= maximumAttachments)
        throw new Error("Attach up to eight files per message");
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
      if (current)
        this.replace(current, { controller: undefined, state: { status: "failed", error: failure(error) } });
    }
    this.pump();
    this.publish();
  }
}
