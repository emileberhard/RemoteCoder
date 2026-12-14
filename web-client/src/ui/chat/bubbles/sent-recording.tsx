import { type ReactNode, useEffect, useRef, useState, useSyncExternalStore } from "react";
import {
  downloadPlaybackClip,
  type PlaybackClip,
  readPlaybackClips,
} from "../../../platform/dictation-playback";
import { type Address, audioOnlyLabel } from "../../../protocol/boundary";
import { useWorkspace } from "../../workspace-context";
import { RecordingPlayer, RecordingTranscript } from "../recording-player";

export function SentRecordings({
  address,
  clientIds,
  standaloneTranscript,
  children,
}: {
  address: Address;
  clientIds: readonly string[];
  standaloneTranscript?: string;
  children: ReactNode;
}) {
  const workspace = useWorkspace();
  const status = useSyncExternalStore(workspace.subscribe, () => workspace.selectedHost?.status);
  const element = useRef<HTMLDivElement>(null);
  const [clips, setClips] = useState<PlaybackClip[]>([]);
  useEffect(() => {
    const node = element.current;
    if (!node || status !== "connected") return;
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
          setClips(values);
        } catch {
          if (!ticket.signal.aborted) {
            if (attempt === 0) retry = setTimeout(() => void read(1), 750);
            else controller = undefined;
          }
        }
      };
      void read(0);
    });
    observer.observe(node);
    return () => {
      observer.disconnect();
      stop();
    };
  }, [address, clientIds, status, workspace]);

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
      {standaloneTranscript && clientIds.length === 1 && clips.length === 1 && clips[0]?.standalone
        ? standaloneTranscript !== audioOnlyLabel && (
            <RecordingTranscript>{standaloneTranscript}</RecordingTranscript>
          )
        : children}
    </div>
  );
}
