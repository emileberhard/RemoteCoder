import { LoaderCircle, Pause, Play } from "lucide-react";
import {
  createContext,
  type ReactNode,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";

type Stop = () => void;

export class RecordingPlayback {
  private active?: Stop;

  claim(stop: Stop) {
    this.stop();
    this.active = stop;
  }

  release(stop: Stop) {
    if (this.active === stop) this.active = undefined;
  }

  stop() {
    const active = this.active;
    this.active = undefined;
    active?.();
  }
}

const PlaybackContext = createContext<RecordingPlayback | undefined>(undefined);

export function RecordingPlaybackProvider({ scope, children }: { scope: string; children: ReactNode }) {
  const [playback] = useState(() => new RecordingPlayback());
  const previousScope = useRef(scope);
  useLayoutEffect(() => {
    if (previousScope.current !== scope) playback.stop();
    previousScope.current = scope;
  }, [playback, scope]);
  useLayoutEffect(() => () => playback.stop(), [playback]);
  useEffect(() => {
    const hide = () => {
      if (document.hidden) playback.stop();
    };
    document.addEventListener("visibilitychange", hide);
    return () => document.removeEventListener("visibilitychange", hide);
  }, [playback]);
  return <PlaybackContext.Provider value={playback}>{children}</PlaybackContext.Provider>;
}

export function useRecordingPlayback() {
  const playback = useContext(PlaybackContext);
  if (!playback) throw new Error("Recording playback needs its chat owner");
  return playback;
}

type PlaybackMedia = { blob: Blob; durationMs?: number; levels?: readonly number[] };
type PlayerState = "idle" | "loading" | "playing" | "paused" | "unavailable";

function clock(seconds: number) {
  return `${Math.floor(seconds / 60)}:${String(Math.floor(seconds % 60)).padStart(2, "0")}`;
}

export function RecordingPlayer({
  load,
  durationMs,
  levels,
  sent = false,
  before,
  after,
}: {
  load?: (signal: AbortSignal) => Promise<PlaybackMedia>;
  durationMs?: number;
  levels?: readonly number[];
  sent?: boolean;
  before?: ReactNode;
  after?: ReactNode;
}) {
  const playback = useRecordingPlayback();
  const [status, setStatus] = useState<PlayerState>("idle");
  const [current, setCurrent] = useState(0);
  const [speed, setSpeed] = useState(1);
  const [loaded, setLoaded] = useState<Pick<PlaybackMedia, "levels" | "durationMs">>();
  const duration = (loaded?.durationMs ?? durationMs ?? 0) / 1000;
  const waveform = loaded?.levels ?? levels;
  const waveformPath = useMemo(
    () =>
      waveform
        ?.map((level, index) => {
          const half = 1 + level * 17;
          return `M${index * 4 + 2} ${19 - half}v${2 * half}`;
        })
        .join(""),
    [waveform],
  );
  const progressId = useId();
  const active = useRef<{ controller: AbortController; stop: Stop; audio?: HTMLAudioElement }>(undefined);
  const retainedPosition = useRef(0);
  const dragging = useRef<{ resume: boolean }>(undefined);

  useLayoutEffect(() => () => active.current?.stop(), []);
  const start = async (operation: NonNullable<typeof active.current>, audio: HTMLAudioElement) => {
    try {
      await audio.play();
    } catch (error) {
      if (active.current !== operation) return;
      if (error instanceof DOMException) {
        if (error.name === "AbortError") return;
        if (error.name === "NotAllowedError") {
          setStatus("paused");
          return;
        }
      }
      operation.stop();
      setStatus("unavailable");
    }
  };

  const play = async () => {
    if (!load || status === "unavailable") return;
    const existing = active.current;
    if (existing?.audio) return start(existing, existing.audio);
    const controller = new AbortController();
    let url: string | undefined;
    const stop = () => {
      controller.abort();
      playback.release(stop);
      if (active.current !== operation) return;
      active.current = undefined;
      dragging.current = undefined;
      const audio = operation.audio;
      if (audio) {
        audio.onpause =
          audio.onplay =
          audio.ontimeupdate =
          audio.onloadedmetadata =
          audio.onended =
          audio.onerror =
            null;
        audio.pause();
        audio.removeAttribute("src");
        audio.load();
      }
      if (url) URL.revokeObjectURL(url);
      setStatus("idle");
    };
    const operation: NonNullable<typeof active.current> = { controller, stop };
    playback.claim(stop);
    active.current = operation;
    setStatus("loading");
    try {
      const media = await load(controller.signal);
      controller.signal.throwIfAborted();
      setLoaded({ durationMs: media.durationMs, levels: media.levels });
      url = URL.createObjectURL(media.blob);
      const audio = new Audio(url);
      operation.audio = audio;
      audio.preload = "metadata";
      audio.playbackRate = speed;
      const update = () => {
        if (dragging.current) return;
        retainedPosition.current = audio.currentTime;
        setCurrent(audio.currentTime);
      };
      audio.ontimeupdate = update;
      audio.onpause = () => {
        setStatus("paused");
        update();
      };
      audio.onplay = () => setStatus("playing");
      audio.onloadedmetadata = () => {
        const length = Number.isFinite(audio.duration) ? audio.duration : (media.durationMs ?? 0) / 1000;
        if (length > 0) {
          setLoaded({ durationMs: length * 1000, levels: media.levels });
          if (retainedPosition.current) audio.currentTime = Math.min(retainedPosition.current, length);
        }
      };
      audio.onended = () => {
        audio.currentTime = 0;
        update();
        stop();
      };
      audio.onerror = () => {
        stop();
        setStatus("unavailable");
      };
      await start(operation, audio);
    } catch {
      if (controller.signal.aborted) return;
      stop();
      setStatus("unavailable");
    }
  };

  const seek = (seconds: number) => {
    retainedPosition.current = seconds;
    setCurrent(seconds);
    if (active.current?.audio) active.current.audio.currentTime = seconds;
  };
  const finishScrub = () => {
    if (!dragging.current) return;
    const { resume } = dragging.current;
    dragging.current = undefined;
    seek(retainedPosition.current);
    if (resume) void play();
  };
  return (
    <div className={`recording-player ${sent ? "sent-recording" : ""}`}>
      <div className="recording-controls">
        {before}
        <button
          type="button"
          className="recording-play"
          aria-label={
            status === "playing"
              ? "Pause recording"
              : status === "loading"
                ? "Cancel loading recording"
                : "Play recording"
          }
          title={status === "unavailable" ? "Recording unavailable" : undefined}
          disabled={!load || status === "unavailable"}
          onClick={() => {
            if (status === "playing") active.current?.audio?.pause();
            else if (status === "loading") active.current?.stop();
            else void play();
          }}
        >
          {status === "playing" ? (
            <Pause size={17} fill="currentColor" />
          ) : status === "loading" ? (
            <LoaderCircle size={17} />
          ) : (
            <Play size={17} fill="currentColor" />
          )}
        </button>
        <div className="recording-track">
          {waveformPath ? (
            <svg viewBox="0 0 256 38" preserveAspectRatio="none" aria-hidden="true">
              <clipPath id={progressId}>
                <rect width={duration ? 256 * Math.min(1, current / duration) : 0} height="38" />
              </clipPath>
              {[false, true].map((progress) => (
                <path
                  key={String(progress)}
                  d={waveformPath}
                  clipPath={progress ? `url(#${progressId})` : undefined}
                  className={progress ? "recording-progress" : "recording-peaks"}
                />
              ))}
            </svg>
          ) : (
            <div className="recording-track-line" aria-hidden="true" />
          )}
          {duration > 0 && status !== "unavailable" && (
            <input
              type="range"
              min={0}
              max={duration}
              step="any"
              value={Math.min(current, duration)}
              aria-label="Seek through recording"
              aria-valuetext={`${clock(Math.min(current, duration))} of ${clock(duration)}`}
              onPointerDown={(event) => {
                if (event.button !== 0) return;
                event.currentTarget.setPointerCapture(event.pointerId);
                const audio = active.current?.audio;
                dragging.current = { resume: Boolean(audio && !audio.paused) };
                audio?.pause();
              }}
              onPointerUp={finishScrub}
              onLostPointerCapture={finishScrub}
              onPointerCancel={finishScrub}
              onChange={(event) => {
                const seconds = Number(event.currentTarget.value);
                if (dragging.current) {
                  retainedPosition.current = seconds;
                  setCurrent(seconds);
                } else seek(seconds);
              }}
            />
          )}
        </div>
        <span className="recording-time">{duration ? clock(current || duration) : "–:––"}</span>
        {sent && (
          <button
            type="button"
            className="recording-speed"
            aria-label={`Playback speed ${speed} times`}
            onClick={() => {
              const next = speed === 1 ? 1.5 : speed === 1.5 ? 2 : 1;
              setSpeed(next);
              if (active.current?.audio) active.current.audio.playbackRate = next;
            }}
          >
            {speed}×
          </button>
        )}
        {after}
      </div>
      {status === "unavailable" && (
        <span className="recording-status" role="status">
          Recording unavailable
        </span>
      )}
    </div>
  );
}

export function RecordingTranscript({ children }: { children: string }) {
  const [expanded, setExpanded] = useState(false);
  const [overflows, setOverflows] = useState(false);
  const text = useRef<HTMLDivElement>(null);
  const id = useId();
  useLayoutEffect(() => {
    const element = text.current;
    if (!element || expanded || !children) return;
    const measure = () => setOverflows(element.scrollHeight > element.clientHeight + 1);
    const resize = new ResizeObserver(measure);
    resize.observe(element);
    measure();
    return () => resize.disconnect();
  }, [expanded, children]);
  return (
    <div className="recording-transcript">
      <div id={id} ref={text} className={expanded ? "transcript-expanded" : "transcript-collapsed"}>
        {children}
      </div>
      {(expanded || overflows) && (
        <button
          type="button"
          aria-expanded={expanded}
          aria-controls={id}
          onClick={() => setExpanded(!expanded)}
        >
          {expanded ? "Show less" : "Show more"}
        </button>
      )}
    </div>
  );
}
