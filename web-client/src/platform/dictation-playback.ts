import { array, type DictationReference, dictationReference, object } from "../protocol/boundary";
import type { FeatureTransport } from "./contracts";
import { dictationWAVLimit, maximumRecordingMilliseconds } from "./dictation-limits";
import { readHostFile } from "./host-files";
import { fileSha256 } from "./sha256";

export type PlaybackClip = DictationReference & {
  clientId: string;
  ordinal: number;
  path: string;
  standalone: boolean;
  bytes: number;
  durationMs?: number;
  levels?: number[];
};

export type PlaybackLookup = { threadId: string; clientIds: readonly string[] } | DictationReference;

const levelCount = 64;

export function waveformPeaks(samples: Float32Array) {
  return Array.from({ length: levelCount }, (_, index) => {
    const start = Math.floor((index * samples.length) / levelCount);
    const end = Math.floor(((index + 1) * samples.length) / levelCount);
    let peak = 0;
    for (let cursor = start; cursor < end; cursor++) peak = Math.max(peak, Math.abs(samples[cursor] ?? 0));
    return Math.min(1, peak);
  });
}

function clientKey(id: string) {
  return /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(id) ? id.toLowerCase() : id;
}

export function playbackClientIds(primary: unknown, merged?: unknown) {
  if (typeof primary !== "string" || !primary) return [];
  if (
    merged !== undefined &&
    (!Array.isArray(merged) || merged.length > 64 || merged.some((id) => typeof id !== "string" || !id))
  )
    return [];
  const previous: string[] = Array.isArray(merged) ? merged : [];
  const ordered = new Map(previous.map((id) => [clientKey(id), id]));
  ordered.delete(clientKey(primary));
  const ids = [...ordered.values(), primary];
  return ids.length <= 64 ? ids : [];
}

export async function readPlaybackClips(
  transport: Pick<FeatureTransport, "request">,
  lookup: PlaybackLookup,
  signal: AbortSignal,
) {
  const ids = "clientIds" in lookup ? lookup.clientIds : [""];
  if (!ids.length || ids.length > 64 || new Set(ids.map(clientKey)).size !== ids.length) return [];
  const value = await transport.request("dictation/playback/read", lookup, { signal, timeout: 15_000 });
  const clips = array(object(value).clips, ids.length * 64);
  const positions = new Map(ids.map((id, index) => [id, index]));
  let last = -1;
  return clips.map((value): PlaybackClip => {
    const entry = object(value);
    const reference = dictationReference(entry);
    const { clientId, ordinal, bytes, path, durationMs, levels } = entry;
    const index = typeof clientId === "string" ? positions.get(clientId) : undefined;
    if (
      !reference ||
      typeof clientId !== "string" ||
      index === undefined ||
      typeof ordinal !== "number" ||
      !Number.isInteger(ordinal) ||
      ordinal < 0 ||
      ordinal >= 64 ||
      typeof path !== "string" ||
      !path.startsWith("/") ||
      typeof bytes !== "number" ||
      !Number.isInteger(bytes) ||
      bytes < 1 ||
      bytes > dictationWAVLimit ||
      (!("clientIds" in lookup) && (ordinal !== 0 || !sameRecording(reference, lookup)))
    )
      throw new Error("Recording details are unavailable");
    const position = index * 64 + ordinal;
    if (position <= last) throw new Error("Recording details are unavailable");
    last = position;
    return {
      ...reference,
      clientId,
      ordinal,
      bytes,
      path,
      standalone: clientId !== "" && entry.standalone === true,
      durationMs:
        typeof durationMs === "number" &&
        Number.isFinite(durationMs) &&
        durationMs > 0 &&
        durationMs <= maximumRecordingMilliseconds
          ? durationMs
          : undefined,
      levels:
        Array.isArray(levels) &&
        levels.length === levelCount &&
        levels.every(
          (level) => typeof level === "number" && Number.isFinite(level) && level >= 0 && level <= 1,
        )
          ? levels
          : undefined,
    };
  });
}

export function sameRecording(left: DictationReference, right: DictationReference) {
  return left.uploadId === right.uploadId && left.sha256 === right.sha256;
}

export async function downloadPlaybackClip(hostId: string, clip: PlaybackClip, signal: AbortSignal) {
  const blob = await readHostFile(hostId, clip.path, "/", signal, clip.bytes);
  if (blob.size !== clip.bytes) throw new Error("Recording size changed");
  const hash = await fileSha256(blob, signal);
  signal.throwIfAborted();
  if (hash !== clip.sha256) throw new Error("Recording contents changed");
  return blob;
}
