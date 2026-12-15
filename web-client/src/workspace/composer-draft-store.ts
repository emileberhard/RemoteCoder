import type { DictationReference, Host, Provider } from "../protocol/boundary";
import { array, dictationReference, object } from "../protocol/boundary";
import { type DraftPaste, pasteCoordinates, restorablePastes } from "./composer-pastes";
import type { VisualPin } from "./visual-context";
export type Attachment = {
  id: string;
  name: string;
  path: string;
} & ({ bytes: number; type: string; sha256: string } | { bytes?: never; type?: never; sha256?: never });
type DictationRange = Readonly<{ location: number; length: number }>;
export type DictationRestore = DictationRange & Readonly<{ everyone: string }>;
export type DraftRecording = DictationReference & Readonly<{ hostId: string; directOnly?: true }>;
export type DictationClip = DictationRange & DraftRecording;
export type TextEdit = Readonly<{ start: number; end: number }>;
export type Draft = {
  revision: number;
  modifiedAt?: number;
  text: string;
  attachments: Attachment[];
  pastes?: DraftPaste[];
  dictationRestores?: DictationRestore[];
  dictationClips?: DictationClip[];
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

export function restorableClips(value: unknown, draft: Pick<Draft, "text" | "pastes">) {
  if (!Array.isArray(value)) return undefined;
  const coordinates = pasteCoordinates(draft.text, draft.pastes ?? []);
  const length = coordinates.editor(draft.text.length) ?? 0;
  const clips: DictationClip[] = [];
  let end = 0;
  for (const entry of value) {
    if (!entry || typeof entry !== "object") continue;
    const reference = dictationReference(entry);
    if (
      !reference ||
      typeof entry.hostId !== "string" ||
      !Number.isSafeInteger(entry.location) ||
      !Number.isSafeInteger(entry.length) ||
      entry.location < end ||
      entry.length < 1 ||
      entry.location + entry.length > length
    )
      continue;
    const start = coordinates.raw(entry.location);
    const limit = entry.location + entry.length;
    if (coordinates.raw(limit) - start !== entry.length) continue;
    end = limit;
    clips.push({
      ...reference,
      hostId: entry.hostId,
      location: entry.location,
      length: entry.length,
      ...(entry.directOnly === true ? { directOnly: true } : {}),
    });
  }
  return clips.length ? clips : undefined;
}

function editedSpan(before: string, after: string, edit?: TextEdit): TextEdit {
  const delta = after.length - before.length;
  if (
    edit &&
    edit.end + delta >= edit.start &&
    before.slice(0, edit.start) === after.slice(0, edit.start) &&
    before.slice(edit.end) === after.slice(edit.end + delta)
  )
    return edit;
  if (before === after) return { start: before.length, end: before.length };
  let start = 0;
  while (start < before.length && start < after.length && before[start] === after[start]) start += 1;
  let suffix = 0;
  while (
    suffix < before.length &&
    suffix < after.length &&
    before[before.length - 1 - suffix] === after[after.length - 1 - suffix]
  )
    suffix += 1;
  const firstPossibleStart = Math.min(start, Math.max(0, before.length - suffix));
  const lastPossibleEnd = Math.max(start - Math.min(0, delta), before.length - suffix);
  return { start: firstPossibleStart, end: lastPossibleEnd };
}

function shiftRange<T extends DictationRange>(range: T, edit: TextEdit, delta: number): T | undefined {
  if (edit.end <= range.location) return { ...range, location: range.location + delta };
  if (edit.start >= range.location + range.length) return range;
  return undefined;
}

function shiftedClips(previous: Draft, text: string, pastes: readonly DraftPaste[], edit: TextEdit) {
  if (!previous.dictationClips?.length) return undefined;
  const old = pasteCoordinates(previous.text, previous.pastes ?? []);
  const next = pasteCoordinates(text, pastes);
  const updated = previous.dictationClips.flatMap((clip) => {
    const shifted = shiftRange(
      { ...clip, location: old.raw(clip.location) },
      edit,
      text.length - previous.text.length,
    );
    if (!shifted) return [];
    const location = next.editor(shifted.location);
    const end = next.editor(shifted.location + shifted.length);
    return location !== undefined && end === location + clip.length ? [{ ...clip, location }] : [];
  });
  return updated.length ? updated : undefined;
}

function serializeDrafts(drafts: ReadonlyMap<string, Draft>) {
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
            dictationClips: restorableClips(draft.dictationClips, value as Draft),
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
  restoreDraft(key: string, previous: Draft | undefined) {
    this.drafts = new Map(this.drafts);
    if (previous) this.drafts.set(key, previous);
    else this.drafts.delete(key);
    this.publish();
  }
  restoreSnapshot(snapshot: ReadonlyMap<string, Draft>) {
    this.drafts = new Map(snapshot);
  }
  private candidate(change: Partial<Draft>, key: string, capturedEdit?: TextEdit) {
    const drafts = new Map(this.drafts);
    const previous = drafts.get(key);
    const edited =
      (change.text !== undefined && change.text !== previous?.text) ||
      (change.attachments !== undefined && change.attachments !== previous?.attachments);
    const edit =
      previous && change.text !== undefined
        ? editedSpan(previous.text, change.text, capturedEdit)
        : undefined;
    const restores =
      !("dictationRestores" in change) && change.text !== undefined && previous && edit
        ? previous.dictationRestores?.flatMap(
            (range) => shiftRange(range, edit, (change.text?.length ?? 0) - previous.text.length) ?? [],
          )
        : undefined;
    drafts.set(key, {
      ...(drafts.get(key) ?? blank(this.current().host)),
      ...change,
      ...(edit && !("dictationRestores" in change)
        ? { dictationRestores: restores?.length ? restores : undefined }
        : {}),
      ...(!("dictationClips" in change) && change.text !== undefined && previous && edit
        ? {
            dictationClips: shiftedClips(previous, change.text, change.pastes ?? previous.pastes ?? [], edit),
          }
        : {}),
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
  update(change: Partial<Draft>, key = this.current().key, edit?: TextEdit) {
    this.drafts = this.candidate(change, key, edit);
    const updated = this.drafts.get(key);
    this.publish();
    clearTimeout(this.persistence);
    this.persistence = setTimeout(() => this.persist(), 1000);
    return updated;
  }
  applyDictation(key: string, text: string, everyone?: string, audio?: DraftRecording) {
    const draft = this.drafts.get(key);
    if (!draft) throw new Error("The original dictation draft is unavailable; the recording was retained.");
    const kept = draft.text.trimEnd();
    const location = !text ? kept.length : kept ? kept.length + 1 : 0;
    const restored = everyone?.trim();
    const edit = { start: kept.length, end: draft.text.length };
    const restores =
      draft.dictationRestores?.flatMap(
        (range) => shiftRange(range, edit, kept.length - draft.text.length) ?? [],
      ) ?? [];
    const clipStart = pasteCoordinates(kept, draft.pastes ?? []).editor(kept.length);
    const clips = shiftedClips(draft, kept, draft.pastes ?? [], edit) ?? [];
    const candidate = this.candidate(
      {
        text: [kept, text].filter(Boolean).join("\n"),
        dictationRestores:
          restored && restored !== text
            ? [...restores, { location, length: text.length, everyone: restored }]
            : restores.length
              ? restores
              : undefined,
        dictationClips:
          audio && text.trim() && clipStart !== undefined
            ? [...clips, { ...audio, location: clipStart + (kept ? 1 : 0), length: text.length }]
            : clips.length
              ? clips
              : undefined,
      },
      key,
    );
    this.commit(candidate);
  }
  appendLink(text: string, key: string, cwd?: string) {
    const previous = this.drafts.get(key)?.text ?? "";
    if (cwd === undefined && (previous === text || previous.endsWith(`\n\n${text}`))) return;
    const change = {
      text: previous ? `${previous}\n\n${text}` : text,
      ...(cwd === undefined ? {} : { cwd }),
    };
    this.commit(this.candidate(change, key, { start: previous.length, end: previous.length }));
  }
  private commit(candidate: Map<string, Draft>) {
    if (!this.storage) throw new Error("Browser draft storage is unavailable. Keep this tab open.");
    const serialized = serializeDrafts(candidate);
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
    let dictationClips = draft.dictationClips;
    for (const restore of [...draft.dictationRestores].sort((left, right) => right.location - left.location))
      if (restore.location + restore.length <= text.length) {
        const before = text.slice(0, restore.location);
        const separator = before && !before.endsWith("\n") ? "\n" : "";
        const end = restore.location + restore.length;
        const next = before + separator + restore.everyone + text.slice(end);
        dictationClips = shiftedClips({ ...draft, text, dictationClips }, next, draft.pastes ?? [], {
          start: restore.location,
          end,
        });
        text = next;
      }
    this.update({ text, dictationRestores: [], dictationClips }, key);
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
