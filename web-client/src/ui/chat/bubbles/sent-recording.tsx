import { type ReactNode, useEffect, useRef, useState } from "react";
import {
  downloadPlaybackClip,
  type PlaybackClip,
  readPlaybackClips,
  sameRecording,
} from "../../../platform/dictation-playback";
import type { Address, DictationReference } from "../../../protocol/boundary";
import { useWorkspace } from "../../workspace-context";
import { RecordingPlayer, RecordingTranscript } from "../recording-player";

export function SentRecordings({
  address,
  clientIds,
  refs,
  standaloneTranscript,
  children,
}: {
  address: Address;
  clientIds: readonly string[];
  refs?: readonly DictationReference[];
  standaloneTranscript?: string;
  children: ReactNode;
}) {
  const workspace = useWorkspace();
  const element = useRef<HTMLDivElement>(null);
  const [clips, setClips] = useState<PlaybackClip[]>([]);
  useEffect(() => {
    const node = element.current;
    if (!node) return;
    let controller: AbortController | undefined;
    let retry: ReturnType<typeof setTimeout>;
    let settled = false;
    const stop = () => {
      controller?.abort();
      controller = undefined;
      clearTimeout(retry);
    };
    const observer = new IntersectionObserver(([entry]) => {
      if (!entry?.isIntersecting) {
        stop();
        return;
      }
      if (controller || settled) return;
      const ticket = new AbortController();
      controller = ticket;
      const read = async (attempt: number) => {
        try {
          const values = await readPlaybackClips(
            workspace.featureTransport(address),
            {
              threadId: address.threadId,
              clientIds,
            },
            ticket.signal,
          );
          if (ticket.signal.aborted) return;
          if (!values.length && attempt < 2) {
            retry = setTimeout(() => void read(attempt + 1), attempt === 0 ? 250 : 750);
            return;
          }
          settled = true;
          setClips(
            values.filter((value) => {
              if (!refs?.length || value.clientId !== clientIds.at(-1)) return true;
              const expected = refs[value.ordinal];
              return expected !== undefined && sameRecording(value, expected);
            }),
          );
        } catch {
          if (!ticket.signal.aborted) settled = true;
        }
      };
      void read(0);
    });
    observer.observe(node);
    return () => {
      observer.disconnect();
      stop();
    };
  }, [address, clientIds, refs, workspace]);

  return (
    <div ref={element}>
      {clips.map((clip) => (
        <RecordingPlayer
          key={`${clip.clientId}:${clip.ordinal}:${clip.uploadId}:${clip.sha256}`}
          sent
          levels={clip.levels}
          durationMs={clip.durationMs}
          load={async (signal) => ({
            blob: await downloadPlaybackClip(address.hostId, clip, signal),
            durationMs: clip.durationMs,
            levels: clip.levels,
          })}
        />
      ))}
      {standaloneTranscript && clientIds.length === 1 && clips.length === 1 && clips[0]?.standalone ? (
        <RecordingTranscript>{standaloneTranscript}</RecordingTranscript>
      ) : (
        children
      )}
    </div>
  );
}
