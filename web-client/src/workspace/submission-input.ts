import {
  audioOnlyLabel,
  type DictationDelivery,
  type DictationSupport,
  type InputPart,
} from "../protocol/boundary";
import { appendAttachedFiles, parseAttachedFiles } from "./attached-files";
import type { Attachment, DictationClip, Draft } from "./composer-draft-store";
import { appendContent, type DraftContent, draftRuns, pasteCoordinates } from "./composer-pastes";
import {
  encodeInlinePrompt,
  encodeInlineText,
  type InlineRun,
  needsInlineEscape,
  parseInlinePastedText,
} from "./inline-pasted-text";
import { restorableComposerRuns } from "./sent-prompt-recall";

export type PromptPart = Extract<InputPart, { type: "rcDictation" | "text" }>;

export const textPart = (text: string): Extract<PromptPart, { type: "text" }> => ({
  type: "text",
  text,
  text_elements: [],
});

export function buildDictatedInput(
  draft: Pick<Draft, "text" | "pastes" | "attachments" | "dictationClips">,
  context: string,
  mode: DictationSupport | undefined,
  reason: (clip: DictationClip) => string | undefined,
) {
  const full = draft.text;
  const body = full.trim();
  const coordinates = pasteCoordinates(full, draft.pastes ?? []);
  const start = coordinates.editor(full.length - full.trimStart().length) ?? 0;
  const end = coordinates.editor(full.trimEnd().length) ?? 0;
  const clips = draft.dictationClips ?? [];
  const input: PromptPart[] = [];
  const fallbacks: DictationDelivery[] = [];
  let pending = "";
  let admitted = 0;
  let position = start;
  let nextClip = 0;
  for (const run of draftRuns(body, draft.pastes ?? [])) {
    if (run.type === "paste") {
      pending += encodeInlinePrompt([run]);
      position += 1;
      continue;
    }
    const limit = position + run.text.length;
    const escapeLiteral = needsInlineEscape(run.text);
    let cursor = 0;
    for (; nextClip < clips.length; nextClip++) {
      const clip = clips[nextClip];
      if (!clip || clip.location >= limit) break;
      const clipStart = Math.max(clip.location, start) - position;
      const clipEnd = Math.min(clip.location + clip.length, end) - position;
      if (clipStart < cursor || clipEnd > run.text.length || clipStart >= clipEnd) continue;
      if (mode === "text" || (mode === "file" && clip.directOnly)) {
        if (run.text.slice(clipStart, clipEnd) === audioOnlyLabel)
          throw new Error(
            "No transcript is available. Enable Send Dictations as Audio with a compatible model or remove the recording.",
          );
        continue;
      }
      const fallback =
        reason(clip) ?? (admitted >= 63 ? "The message has too many dictation clips." : undefined);
      if (fallback) {
        if (run.text.slice(clipStart, clipEnd) === audioOnlyLabel)
          throw new Error(`No transcript is available. ${fallback}`);
        fallbacks.push({ ordinal: admitted + fallbacks.length, mode: "text", reason: fallback });
        continue;
      }
      pending += encodeInlineText(run.text.slice(cursor, clipStart), escapeLiteral);
      if (pending) input.push(textPart(pending));
      pending = "";
      admitted += 1;
      input.push({
        type: "rcDictation",
        text: encodeInlineText(run.text.slice(clipStart, clipEnd), escapeLiteral),
        uploadId: clip.uploadId,
        sha256: clip.sha256,
      });
      cursor = clipEnd;
    }
    pending += encodeInlineText(run.text.slice(cursor), escapeLiteral);
    position = limit;
  }
  if (context) pending += (pending || input.length ? "\n\n" : "") + context;
  if (draft.attachments.length) {
    const paths = draft.attachments.map((file) => file.path);
    pending = pending
      ? appendAttachedFiles(pending, paths)
      : (input.length ? "\n\n" : "") + appendAttachedFiles("", paths);
  }
  if (pending) input.push(textPart(pending));
  return { input, fallbacks };
}

export function restorableSubmission(input: readonly InputPart[], hostId: string) {
  if (!input.some((part) => part.type === "rcDictation")) {
    const restored = restorableComposerRuns(input);
    return restored && { ...restored, clips: [], paths: [] };
  }
  const last = input.at(-1);
  const footer = last?.type === "text" ? parseAttachedFiles(last.text) : undefined;
  const runs: InlineRun[] = [];
  const clips: DictationClip[] = [];
  const visualPins: NonNullable<ReturnType<typeof restorableComposerRuns>>["visualPins"] = [];
  let position = 0;
  for (const part of input) {
    if (part.type !== "text" && part.type !== "rcDictation") return undefined;
    const text = part === last && footer ? footer.body : part.text;
    const parsed = parseInlinePastedText(text);
    const decoded = parsed?.runs ?? [{ type: "text" as const, text }];
    for (const context of parsed?.visualContexts ?? [])
      for (const pin of context.pins)
        visualPins.push({
          title: context.title,
          version: context.version,
          label: pin.label,
          selector: pin.selector,
        });
    const length = decoded.reduce((total, run) => total + (run.type === "text" ? run.text.length : 1), 0);
    if (part.type === "rcDictation")
      clips.push({ hostId, uploadId: part.uploadId, sha256: part.sha256, location: position, length });
    runs.push(...decoded);
    position += length;
  }
  return { runs, visualPins, clips, paths: footer?.paths ?? [] };
}

export function restoreQueuedAttachments(existing: Attachment[], paths: readonly string[]) {
  const known = new Set(existing.map((file) => file.path));
  return [
    ...existing,
    ...paths.flatMap((path) => {
      if (known.has(path)) return [];
      known.add(path);
      return [{ path, id: crypto.randomUUID(), name: path.split("/").at(-1) || path }];
    }),
  ];
}

export function appendSubmission(
  draft: DraftContent & { dictationClips?: readonly DictationClip[] },
  runs: readonly InlineRun[],
  clips: readonly DictationClip[],
) {
  const offset =
    (pasteCoordinates(draft.text, draft.pastes).editor(draft.text.length) ?? 0) + (draft.text ? 1 : 0);
  return {
    ...appendContent(draft, runs),
    dictationClips: [
      ...(draft.dictationClips ?? []),
      ...clips.map((clip) => ({ ...clip, location: clip.location + offset })),
    ],
  };
}

const gatewayDeliveryReasons = new Map([
  ["missing", "The recording is no longer available."],
  ["unavailable", "The recording is no longer available."],
  ["uploadUnavailable", "The recording is no longer available."],
  ["modelUnsupported", "This model or route can only use the transcript."],
  ["unsupportedRoute", "This model or route can only use the transcript."],
  ["invalidAudio", "The recording format is unsupported."],
  ["unsupportedFormat", "The recording format is unsupported."],
  ["clipLimit", "The recording exceeds the audio limit."],
  ["requestLimit", "The message exceeds the audio limit."],
  ["providerLimit", "The message exceeds the audio limit."],
]);

export function displayDeliveries(
  confirmed: readonly DictationDelivery[] = [],
  fallbacks: readonly DictationDelivery[] = [],
): readonly DictationDelivery[] {
  const deliveries = confirmed.map((entry) => {
    let ordinal = entry.ordinal;
    for (const fallback of fallbacks) {
      if (fallback.ordinal > ordinal) break;
      ordinal++;
    }
    const reason = entry.reason && (gatewayDeliveryReasons.get(entry.reason) ?? entry.reason);
    return { ...entry, ordinal, ...(reason ? { reason } : {}) };
  });
  return [...deliveries, ...fallbacks].sort((a, b) => a.ordinal - b.ordinal);
}
