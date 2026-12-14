import type { DictationClip, Draft, TextEdit } from "./composer-draft-store";
import { pasteCoordinates } from "./composer-pastes";

export function draftRecordingSpans({
  text,
  pastes,
  dictationClips,
}: Pick<Draft, "text" | "pastes" | "dictationClips">) {
  const coordinates = pasteCoordinates(text, pastes ?? []);
  let start = 0;
  const occurrences = new Map<string, number>();
  return (dictationClips ?? []).map((clip) => {
    const end = coordinates.raw(clip.location);
    const textSpan = { start, end };
    start = end + clip.length;
    const recordingKey = `${clip.uploadId}:${clip.sha256}`;
    const occurrence = (occurrences.get(recordingKey) ?? 0) + 1;
    occurrences.set(recordingKey, occurrence);
    return {
      key: `${recordingKey}:${occurrence}`,
      textSpan,
      recordingSpan: { start: end, end: start },
      clip,
    };
  });
}

export function removeDraftRecording(
  draft: Draft,
  clip: DictationClip,
  span: TextEdit,
  keepTranscript: boolean,
) {
  if (keepTranscript) return { dictationClips: draft.dictationClips?.filter((current) => current !== clip) };
  return { text: draft.text.slice(0, span.start) + draft.text.slice(span.end) };
}
