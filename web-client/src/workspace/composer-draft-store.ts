import type { Host, Provider } from "../protocol/boundary";
import { array, object } from "../protocol/boundary";
import { type DraftPaste, restorablePastes } from "./composer-pastes";
import type { VisualPin } from "./visual-context";
export type Attachment = {
  id: string;
  name: string;
  bytes: number;
  type: string;
  path: string;
  sha256: string;
};
export type DictationRestore = Readonly<{ location: number; length: number; everyone: string }>;
export type Draft = {
  revision: number;
  modifiedAt?: number;
  text: string;
  attachments: Attachment[];
  pastes?: DraftPaste[];
  dictationRestores?: DictationRestore[];
  model: string;
  provider: Provider;
  effort: string;
  fast: boolean;
  serviceTier?: string | null;
  cwd: string;
  uncertain?: string;
  forkPoint?: Readonly<{ threadId: string; lastTurnId: string }>;
  visualPins?: VisualPin[];
};
export const draftHasContent = (draft: Draft) =>
  Boolean(draft.text.trim() || draft.attachments.length || draft.visualPins?.length);
export const blank = (host?: Host): Draft => ({
  revision: 0,
  text: "",
  attachments: [],
  model: "",
  provider: "codex",
  effort: "",
  fast: false,
  cwd: host?.cwd ?? "",
});

export function reportedServiceTier(value: unknown): string | null | undefined {
  if (value === null || value === "default") return null;
  return typeof value === "string" ? value : undefined;
}

export type ConversationSpeed = "standard" | "fast" | "ultrafast";
export function draftSpeed(draft: Pick<Draft, "fast" | "serviceTier">): ConversationSpeed {
  if (draft.serviceTier === "ultrafast") return "ultrafast";
  return draft.fast ? "fast" : "standard";
}

export function fastServiceTier(tier: string | null | undefined) {
  return tier === "fast" || tier === "priority" || tier === "ultrafast";
}

export function supportedServiceTier(
  tier: string | null | undefined,
  choice: { fast: boolean; ultrafast?: boolean },
) {
  if (tier === "ultrafast") return choice.ultrafast ? tier : undefined;
  if (tier === "fast" || tier === "priority") return choice.fast ? tier : null;
  return tier;
}

const draftStorageKey = "remotecoder.web.drafts.v1";
export const maximumDraftDocumentLength = 1024 * 1024;
export const maximumDraftTextLength = 256_000;
export const maximumDraftCount = 32;

function restorableDraft(key: unknown, draft: Record<string, unknown>) {
  return (
    typeof key === "string" &&
    typeof draft.text === "string" &&
    draft.text.length <= maximumDraftTextLength &&
    Array.isArray(draft.attachments) &&
    restorablePastes(draft.pastes) !== undefined
  );
}

function restorableRestores(value: unknown, text: string): DictationRestore[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const restores = value.filter(
    (entry): entry is DictationRestore =>
      Number.isSafeInteger(entry?.location) &&
      Number.isSafeInteger(entry?.length) &&
      typeof entry?.everyone === "string" &&
      entry.location >= 0 &&
      entry.length >= 0 &&
      entry.location + entry.length <= text.length,
  );
  return restores.length ? restores : undefined;
}

function shiftedRestores(restores: readonly DictationRestore[] | undefined, before: string, after: string) {
  if (!restores?.length) return undefined;
  let start = 0;
  while (start < before.length && start < after.length && before[start] === after[start]) start += 1;
  let suffix = 0;
  while (
    suffix < before.length - start &&
    suffix < after.length - start &&
    before[before.length - 1 - suffix] === after[after.length - 1 - suffix]
  )
    suffix += 1;
  const removedEnd = before.length - suffix;
  const delta = after.length - before.length;
  const kept = restores.flatMap((restore) =>
    removedEnd <= restore.location
      ? [{ ...restore, location: restore.location + delta }]
      : start < restore.location + restore.length
        ? []
        : [restore],
  );
  return kept.length ? kept : undefined;
}

function serializeDictationDrafts(drafts: ReadonlyMap<string, Draft>) {
  if (
    drafts.size > maximumDraftCount ||
    [...drafts.values()].some((draft) => draft.text.length > maximumDraftTextLength)
  )
    throw new Error("The draft exceeds browser storage limits. Keep this tab open until it is sent.");
  const raw = JSON.stringify([...drafts]);
  if (raw.length > maximumDraftDocumentLength)
    throw new Error("The draft exceeds browser storage limits. Keep this tab open until it is sent.");
  return raw;
}

export class ComposerDraftStore {
  private drafts = new Map<string, Draft>();
  private persistence?: ReturnType<typeof setTimeout>;
  private failedSave?: string;
  constructor(
    private readonly storage: Storage | undefined,
    private readonly current: () => { key: string; host: Host | undefined },
    private readonly protectedKeys: () => Set<string>,
    private readonly publish: () => void,
  ) {}
  get saveError() {
    return this.failedSave;
  }
  get snapshot(): ReadonlyMap<string, Draft> {
    return this.drafts;
  }
  get(key: string) {
    return this.drafts.get(key);
  }
  restore() {
    const raw = this.storage?.getItem(draftStorageKey);
    if (raw && raw.length <= maximumDraftDocumentLength) {
      for (const pair of array(JSON.parse(raw), maximumDraftCount)) {
        const [key, value] = array(pair, 2);
        const draft = object(value);
        if (typeof key === "string" && restorableDraft(key, draft))
          this.drafts.set(key, {
            ...(value as Draft),
            dictationRestores: restorableRestores(draft.dictationRestores, String(draft.text)),
            modifiedAt:
              Number.isSafeInteger(draft.modifiedAt) && Number(draft.modifiedAt) >= 0
                ? Number(draft.modifiedAt)
                : undefined,
          });
      }
    }
  }
  restoreUncertain(key: string, sourceKey: string, id: string) {
    const draft = this.drafts.get(key) ?? this.drafts.get(sourceKey);
    if (draft) this.drafts.set(key, { ...draft, uncertain: id });
  }
  remove(key: string) {
    this.drafts = new Map(this.drafts);
    this.drafts.delete(key);
  }
  restoreSnapshot(snapshot: ReadonlyMap<string, Draft>) {
    this.drafts = new Map(snapshot);
  }
  private candidate(change: Partial<Draft>, key: string) {
    const drafts = new Map(this.drafts);
    const previous = drafts.get(key);
    const edited =
      (change.text !== undefined && change.text !== previous?.text) ||
      (change.attachments !== undefined && change.attachments !== previous?.attachments);
    const restores =
      change.dictationRestores === undefined && change.text !== undefined && previous
        ? { dictationRestores: shiftedRestores(previous.dictationRestores, previous.text, change.text) }
        : {};
    drafts.set(key, {
      ...(drafts.get(key) ?? blank(this.current().host)),
      ...change,
      ...restores,
      modifiedAt: edited ? Date.now() : drafts.get(key)?.modifiedAt,
      revision:
        Math.max(drafts.get(key)?.revision ?? 0, change.revision ?? 0) +
        (Object.keys(change).some((field) => field !== "uncertain") ? 1 : 0),
    });
    while (drafts.size > maximumDraftCount) {
      const protectedKeys = this.protectedKeys();
      const oldest = [...drafts.keys()].find(
        (candidate) => candidate !== key && candidate !== this.current().key && !protectedKeys.has(candidate),
      );
      if (!oldest)
        throw new Error("All saved drafts are awaiting delivery. Resolve one before adding another.");
      drafts.delete(oldest);
    }
    return drafts;
  }
  update(change: Partial<Draft>, key = this.current().key) {
    this.drafts = this.candidate(change, key);
    this.publish();
    clearTimeout(this.persistence);
    this.persistence = setTimeout(() => this.persist(), 1000);
  }
  applyDictation(key: string, text: string, everyone?: string) {
    const draft = this.drafts.get(key);
    if (!draft) throw new Error("The original dictation draft is unavailable; the recording was retained.");
    const kept = draft.text.trimEnd();
    const location = !text ? kept.length : kept ? kept.length + 1 : 0;
    const restored = everyone?.trim();
    const restores = shiftedRestores(draft.dictationRestores, draft.text, kept) ?? [];
    const candidate = this.candidate(
      {
        text: [kept, text].filter(Boolean).join("\n"),
        ...(restored && restored !== text
          ? { dictationRestores: [...restores, { location, length: text.length, everyone: restored }] }
          : {}),
      },
      key,
    );
    if (!this.storage) throw new Error("Browser draft storage is unavailable. Keep this tab open.");
    const serialized = serializeDictationDrafts(candidate);
    try {
      this.storage.setItem(draftStorageKey, serialized);
    } catch {
      throw new Error("The browser could not save your draft. Keep this tab open until it is sent.");
    }
    clearTimeout(this.persistence);
    this.drafts = candidate;
    this.publish();
  }
  restoreEveryone(key = this.current().key) {
    const draft = this.drafts.get(key);
    if (!draft?.dictationRestores?.length) return;
    let text = draft.text;
    for (const restore of [...draft.dictationRestores].sort((left, right) => right.location - left.location))
      if (restore.location + restore.length <= text.length) {
        const before = text.slice(0, restore.location);
        const separator = before && !before.endsWith("\n") ? "\n" : "";
        text = before + separator + restore.everyone + text.slice(restore.location + restore.length);
      }
    this.update({ text, dictationRestores: [] }, key);
  }
  persist(required = false) {
    const message = "The browser could not save your draft. Keep this tab open until it is sent.";
    try {
      this.storage?.setItem(draftStorageKey, JSON.stringify([...this.drafts]));
      if (this.failedSave) {
        this.failedSave = undefined;
        this.publish();
      }
    } catch {
      if (required) throw new Error(message);
      if (this.failedSave !== message) {
        this.failedSave = message;
        this.publish();
      }
    }
  }

  flush() {
    clearTimeout(this.persistence);
    this.persist();
  }
  flushRequired() {
    clearTimeout(this.persistence);
    if (!this.storage) throw new Error("Browser draft storage is unavailable. Keep this tab open.");
    this.persist(true);
  }
}
