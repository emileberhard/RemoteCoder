import { type Rpc, RpcError } from "../gateway";
import type { ConversationSpeed } from "./composer-draft-store";
import { failure } from "./load-state";

export type MetadataSelection = Readonly<{
  sessionID: string;
  modelID: string;
  reasoningSelectionID: string;
  fastModeEnabled: boolean | null;
  speed?: "ultrafast";
  source: "selection";
}>;
export type MetadataRecord = MetadataSelection & Readonly<{ updatedAt: number; serverRevision: number }>;
type Pending = {
  selection: MetadataSelection;
  expectedRevision: number;
  mutationId: string;
  createdAt: number;
};
export type MetadataStatus = Readonly<{ error?: string; conflicts: ReadonlySet<string> }>;

const maximumPending = 200;

export const rememberedSpeed = (record: Pick<MetadataSelection, "fastModeEnabled" | "speed"> | undefined) =>
  record?.speed ??
  (record?.fastModeEnabled == null ? undefined : record.fastModeEnabled ? "fast" : "standard");

function record(value: unknown): MetadataRecord | undefined {
  if (!value || typeof value !== "object") return undefined;
  const entry = value as Record<string, unknown>;
  if (
    typeof entry.sessionID !== "string" ||
    typeof entry.modelID !== "string" ||
    typeof entry.reasoningSelectionID !== "string" ||
    typeof entry.updatedAt !== "number"
  )
    return undefined;
  return {
    sessionID: entry.sessionID,
    modelID: entry.modelID,
    reasoningSelectionID: entry.reasoningSelectionID,
    fastModeEnabled: typeof entry.fastModeEnabled === "boolean" ? entry.fastModeEnabled : null,
    ...(entry.speed === "ultrafast" ? { speed: "ultrafast" as const } : {}),
    source: "selection",
    updatedAt: entry.updatedAt,
    serverRevision: typeof entry.serverRevision === "number" ? entry.serverRevision : 0,
  };
}

const sameSelection = (left: MetadataSelection | undefined, right: MetadataSelection | undefined) =>
  left !== undefined &&
  right !== undefined &&
  left.modelID === right.modelID &&
  left.reasoningSelectionID === right.reasoningSelectionID &&
  left.fastModeEnabled === right.fastModeEnabled &&
  left.speed === right.speed;

function metadataConflict(error: unknown) {
  if (!(error instanceof RpcError) || !error.data || typeof error.data !== "object") return undefined;
  const data = error.data as Record<string, unknown>;
  return data.kind === "metadataConflict" ? { current: record(data.current) } : undefined;
}

export class ConversationMetadata {
  private acknowledged = new Map<string, MetadataRecord>();
  private pending = new Map<string, Pending>();
  private knownRevision?: string;
  private loaded = false;
  private syncing?: Promise<void>;
  private again = false;
  private conflicts = new Set<string>();
  private error?: string;
  private unreadable = false;

  constructor(
    private readonly storageIdentity: string,
    private readonly rpc: () => Rpc,
    private readonly storage: Storage | undefined,
    private readonly publish: () => void,
  ) {
    this.pending = this.restore();
  }

  get status(): MetadataStatus {
    return { error: this.error, conflicts: this.conflicts };
  }
  get read() {
    return this.loaded;
  }
  saved(threadId: string): MetadataRecord | undefined {
    const pending = this.pending.get(threadId);
    if (pending) return { ...pending.selection, updatedAt: pending.createdAt, serverRevision: 0 };
    return this.acknowledged.get(threadId);
  }
  upsert(
    threadId: string,
    modelID: string,
    reasoningSelectionID: string,
    speed: ConversationSpeed | undefined,
  ) {
    const remembered = speed ?? rememberedSpeed(this.saved(threadId));
    const selection: MetadataSelection = {
      sessionID: threadId,
      modelID: modelID.trim(),
      reasoningSelectionID: reasoningSelectionID.trim(),
      fastModeEnabled: remembered === undefined ? null : remembered !== "standard",
      ...(remembered === "ultrafast" ? { speed: "ultrafast" as const } : {}),
      source: "selection",
    };
    if (!selection.modelID || !selection.reasoningSelectionID) return;
    const queued = this.pending.get(threadId);
    if (sameSelection(queued?.selection, selection)) return void this.sync(false);
    if (!queued && sameSelection(this.acknowledged.get(threadId), selection)) return;
    if (!queued && this.pending.size >= maximumPending) {
      this.error = "Conversation settings could not be synchronized: too many unsent changes";
      this.publish();
      return;
    }
    this.pending.set(threadId, {
      selection,
      expectedRevision: this.acknowledged.get(threadId)?.serverRevision ?? 0,
      mutationId: crypto.randomUUID(),
      createdAt: Date.now() / 1000,
    });
    this.conflicts.delete(threadId);
    this.persist();
    void this.sync(false);
  }
  resolveConflict(threadId: string, keepLocal: boolean) {
    if (!this.conflicts.has(threadId)) return Promise.resolve();
    const pending = this.pending.get(threadId);
    if (keepLocal && pending)
      this.pending.set(threadId, {
        ...pending,
        expectedRevision: this.acknowledged.get(threadId)?.serverRevision ?? 0,
        mutationId: crypto.randomUUID(),
        createdAt: Date.now() / 1000,
      });
    else this.pending.delete(threadId);
    this.conflicts.delete(threadId);
    this.persist();
    this.publish();
    return this.sync(!keepLocal);
  }
  sync(refresh = true): Promise<void> {
    if (this.syncing) {
      this.again ||= refresh || this.pending.size > 0;
      return this.syncing;
    }
    const run = this.perform(refresh).finally(() => {
      if (this.syncing === run) this.syncing = undefined;
      if (this.again) {
        this.again = false;
        void this.sync(true);
      }
    });
    this.syncing = run;
    return run;
  }

  private async perform(refresh: boolean) {
    try {
      if (refresh || !this.loaded) await this.refresh();
      for (const [threadId, pending] of [...this.pending]) {
        if (this.conflicts.has(threadId)) continue;
        try {
          const applied = record(
            await this.rpc().call("conversation/metadata/update", {
              selection: pending.selection,
              expectedRevision: pending.expectedRevision,
              mutationId: pending.mutationId,
            }),
          );
          if (!applied || applied.sessionID !== threadId || applied.serverRevision <= 0)
            throw new Error("Gateway sent an invalid settings record");
          this.acknowledge(applied);
          const current = this.pending.get(threadId);
          if (current?.mutationId === pending.mutationId) this.pending.delete(threadId);
          else if (current && current.expectedRevision === pending.expectedRevision) {
            current.expectedRevision = applied.serverRevision;
            this.again = true;
          }
        } catch (error) {
          const conflict = metadataConflict(error);
          if (!conflict) throw error;
          if (conflict.current) this.acknowledge(conflict.current);
          else this.acknowledged.delete(threadId);
          if (sameSelection(this.pending.get(threadId)?.selection, conflict.current))
            this.pending.delete(threadId);
          else this.conflicts.add(threadId);
        }
        this.persist();
      }
      if (!this.unreadable) this.error = undefined;
    } catch (error) {
      this.error = `Conversation settings could not be synchronized: ${failure(error)}`;
    }
    this.publish();
  }
  private async refresh() {
    const requested = this.knownRevision;
    const result = (await this.rpc().call("conversation/metadata/read", {
      knownRevision: requested ?? null,
    })) as Record<string, unknown>;
    if (result?.unchanged === true) {
      if (!requested || result.revision !== requested)
        throw new Error("Gateway sent an invalid settings snapshot");
    } else {
      if (!Array.isArray(result?.entries)) throw new Error("Gateway sent an invalid settings snapshot");
      const entries = new Map<string, MetadataRecord>();
      for (const value of result.entries) {
        const entry = record(value);
        if (entry) entries.set(entry.sessionID, entry);
      }
      this.acknowledged = entries;
      this.knownRevision = typeof result.revision === "string" ? result.revision : undefined;
    }
    this.loaded = true;
  }
  private acknowledge(entry: MetadataRecord) {
    this.acknowledged.set(entry.sessionID, entry);
    this.knownRevision = undefined;
  }
  private get storageKey() {
    return `remotecoder.conversationMetadata.v1.${this.storageIdentity}`;
  }
  private restore() {
    const pending = new Map<string, Pending>();
    try {
      const saved = JSON.parse(this.storage?.getItem(this.storageKey) ?? "[]");
      if (!Array.isArray(saved)) return pending;
      for (const entry of saved.slice(0, maximumPending)) {
        const selection = record({ ...entry?.selection, updatedAt: 0 });
        if (
          selection &&
          typeof entry.mutationId === "string" &&
          Number.isSafeInteger(entry.expectedRevision) &&
          typeof entry.createdAt === "number"
        ) {
          const { updatedAt: _updatedAt, serverRevision: _serverRevision, ...rest } = selection;
          pending.set(rest.sessionID, {
            selection: rest,
            expectedRevision: entry.expectedRevision,
            mutationId: entry.mutationId,
            createdAt: entry.createdAt,
          });
        }
      }
    } catch {
      this.unreadable = true;
      this.error = "Saved conversation settings could not be read. Browser storage was left untouched.";
    }
    return pending;
  }
  private persist() {
    if (this.unreadable) return;
    try {
      if (this.pending.size)
        this.storage?.setItem(this.storageKey, JSON.stringify([...this.pending.values()]));
      else this.storage?.removeItem(this.storageKey);
    } catch (error) {
      this.error = `Conversation settings could not be saved: ${failure(error)}`;
    }
  }
}
