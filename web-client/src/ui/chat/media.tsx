import { AudioLines, Mic, MicOff, Play, Square, Trash2, Volume2, X } from "lucide-react";
import { createContext, type ReactNode, useCallback, useContext, useEffect, useRef, useState } from "react";
import {
  BrowserDictation,
  BrowserSpeechOutput,
  BrowserVoiceSession,
  boundedVoiceHistory,
  type DictationState,
  type SavedRecording,
  type SpeechOutputState,
  type VoiceHistoryItem,
  type VoiceState,
} from "../../platform";
import { effectiveVoice, voiceTitle } from "../../platform/voice";
import { LevelMeter } from "../../platform/level-meter";
import { addressKey } from "../../protocol/boundary";
import { defaultTranscriptionModel } from "../../transcription-settings";
import type { Conversation } from "../../workspace/conversation-session";
import { Dialog } from "../design-system/dialog";
import { IconButton } from "../design-system/icon-button";
import { useWorkspace } from "../workspace-context";

const SpeechContext = createContext<{
  state: SpeechOutputState;
  active?: string;
  speak(id: string, text: string): void;
}>({ state: { status: "idle" }, speak: () => undefined });

export function MediaProvider({ hostId, children }: { hostId?: string; children: ReactNode }) {
  const workspace = useWorkspace();
  const service = useRef<BrowserSpeechOutput | undefined>(undefined);
  const [state, setState] = useState<SpeechOutputState>({ status: "idle" });
  const [active, setActive] = useState<string>();
  useEffect(() => {
    setState({ status: "idle" });
    setActive(undefined);
    if (!hostId) return;
    const output = new BrowserSpeechOutput(hostId, setState);
    service.current = output;
    return () => {
      output.dispose();
      if (service.current === output) service.current = undefined;
    };
  }, [hostId]);
  const speak = (id: string, text: string) => {
    if (active === id && (state.status === "speaking" || state.status === "preparing")) {
      service.current?.cancel();
      setActive(undefined);
      return;
    }
    setActive(id);
    void service.current?.speak(text).catch((error) => workspace.report(error));
  };
  return <SpeechContext.Provider value={{ state, active, speak }}>{children}</SpeechContext.Provider>;
}

export function SpeakButton({ id, text }: { id: string; text: string }) {
  const speech = useContext(SpeechContext);
  const active = speech.active === id && ["speaking", "preparing"].includes(speech.state.status);
  return (
    <button
      type="button"
      className={`icon-button speak-button ${active ? "active" : ""}`}
      aria-label={active ? "Stop spoken reply" : "Read reply aloud"}
      title={active ? "Stop spoken reply" : "Read reply aloud"}
      onClick={() => speech.speak(id, text)}
    >
      {active ? <Square size={13} /> : <Volume2 size={15} />}
    </button>
  );
}

export function DictationProvider({ children }: { children: ReactNode }) {
  const workspace = useWorkspace();
  const hostId = workspace.selectedHost?.host.id;
  const selectedTarget = workspace.selectedHost?.target;
  const service = useRef<BrowserDictation | undefined>(undefined);
  const owner = useRef<{ key?: string }>({});
  const [state, setState] = useState<DictationState>({ status: "idle" });
  const [saved, setSaved] = useState<SavedRecording[]>([]);
  const [retrying, setRetrying] = useState<string>();
  const [failures, setFailures] = useState<ReadonlyMap<string, string>>(new Map());
  const refresh = useCallback(async (dictation: BrowserDictation) => {
    const recordings = await dictation.recoveries();
    if (service.current === dictation) setSaved(recordings);
  }, []);
  useEffect(() => {
    setState({ status: "idle" });
    setSaved([]);
    if (!hostId) return;
    const capturedOwner: { key?: string } = {};
    owner.current = capturedOwner;
    const dictation = new BrowserDictation(
      hostId,
      (next) => {
        if (service.current !== dictation) return;
        setState(next);
        if (next.status === "failed" || next.status === "idle")
          void refresh(dictation).catch((error) => workspace.report(error));
      },
      (text) => {
        const key = capturedOwner.key;
        if (!key) throw new Error("The original dictation draft is unavailable; the recording was retained.");
        workspace.applyDictation(key, text);
      },
      () => ({
        model: workspace.preference("transcription.model") ?? defaultTranscriptionModel,
        language: workspace.preference("transcription.language") ?? "automatic",
      }),
      { request: workspace.featureTransport(selectedTarget).request },
    );
    service.current = dictation;
    void refresh(dictation).catch((error) => workspace.report(error));
    return () => {
      if (service.current === dictation) service.current = undefined;
      if (dictation.state.status === "recording" || dictation.state.status === "transcribing")
        void dictation
          .interrupt()
          .catch((error) => workspace.report(error))
          .finally(() => dictation.dispose());
      else dictation.dispose();
    };
  }, [hostId, selectedTarget, workspace, refresh]);
  const execute = (operation: (dictation: BrowserDictation) => Promise<void>) => {
    const dictation = service.current;
    if (!dictation) return;
    void operation(dictation)
      .catch((error) => workspace.report(error))
      .finally(() => void refresh(dictation).catch((error) => workspace.report(error)));
  };
  const captureOwner = () => {
    owner.current.key = workspace.draftKey;
    workspace.updateDraft({}, owner.current.key);
  };
  const retry = (id: string) => {
    const dictation = service.current;
    if (!dictation) return;
    captureOwner();
    setRetrying(id);
    void dictation
      .retry(id)
      .then(() =>
        setFailures((current) => {
          const next = new Map(current);
          next.delete(id);
          return next;
        }),
      )
      .catch((error) =>
        setFailures((current) => new Map(current).set(id, error instanceof Error ? error.message : String(error))),
      )
      .finally(() => {
        setRetrying(undefined);
        void refresh(dictation).catch((error) => workspace.report(error));
      });
  };
  return (
    <DictationContext.Provider
      value={{ hostId, service, owner, state, saved, retrying, failures, execute, captureOwner, retry, refresh }}
    >
      {children}
    </DictationContext.Provider>
  );
}

type DictationValue = {
  hostId?: string;
  service: { current: BrowserDictation | undefined };
  owner: { current: { key?: string } };
  state: DictationState;
  saved: SavedRecording[];
  retrying?: string;
  failures: ReadonlyMap<string, string>;
  execute(operation: (dictation: BrowserDictation) => Promise<void>): void;
  captureOwner(): void;
  retry(id: string): void;
  refresh(dictation: BrowserDictation): Promise<void>;
};
const DictationContext = createContext<DictationValue | undefined>(undefined);
function useDictation() {
  const value = useContext(DictationContext);
  if (!value) throw new Error("Dictation controls need a DictationProvider");
  return value;
}

export function DictationControl() {
  const workspace = useWorkspace();
  const { hostId, service, owner, state, execute, captureOwner, refresh } = useDictation();
  const busy = state.status === "starting" || state.status === "transcribing";
  const [quick, setQuick] = useState<QuickPhase>();
  const press = useRef<{ timer: ReturnType<typeof setTimeout>; held: boolean; zone: DOMRect } | undefined>(
    undefined,
  );
  const suppressClick = useRef(false);
  const linger = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  useEffect(
    () => () => {
      clearTimeout(press.current?.timer);
      clearTimeout(linger.current);
    },
    [],
  );
  const settle = (phase: "sending" | "unsent" | undefined) => {
    clearTimeout(linger.current);
    setQuick(phase);
    if (phase) linger.current = setTimeout(() => setQuick(undefined), phase === "sending" ? 1500 : 1200);
  };
  const releaseQuick = (release: "sends" | "edits") => {
    const dictation = service.current;
    const key = owner.current.key;
    if (!dictation) return settle(undefined);
    if (!dictation.liveStream) {
      dictation.cancel();
      return settle(release === "sends" ? "unsent" : undefined);
    }
    if (release === "edits") {
      settle(undefined);
      execute((current) => current.finish());
      return;
    }
    setQuick("sending");
    void dictation
      .finish()
      .then(async () => {
        if (workspace.draftKey !== key) throw new Error("Not sent");
        await workspace.send();
        settle("sending");
      })
      .catch(() => settle("unsent"))
      .finally(() => void refresh(dictation).catch((error) => workspace.report(error)));
  };
  const stream = state.status === "recording" ? service.current?.liveStream : undefined;
  const held = quick === "held-sends" || quick === "held-edits";
  return (
    <div className="dictation-control">
      {quick && (
        <div className={`quick-dictation-bar ${quick}`} aria-live="polite">
          <span>{quickHints[quick]}</span>
          {held && stream && <DictationWaveform stream={stream} />}
        </div>
      )}
      {!quick && stream && <DictationWaveform stream={stream} />}
      <button
        type="button"
        className={`icon-button ${state.status === "recording" ? "recording" : ""} ${held ? "held" : ""}`}
        onPointerDown={(event) => {
          if (!hostId || busy || state.status === "recording" || event.button !== 0) return;
          event.currentTarget.setPointerCapture(event.pointerId);
          const rect = event.currentTarget.getBoundingClientRect();
          const reach = 48;
          const zone = new DOMRect(rect.x - reach, rect.y - reach, rect.width + reach * 2, rect.height + reach * 2);
          clearTimeout(press.current?.timer);
          const current = {
            held: false,
            zone,
            timer: setTimeout(() => {
              current.held = true;
              clearTimeout(linger.current);
              setQuick("held-sends");
              captureOwner();
              execute((dictation) => dictation.start());
            }, 350),
          };
          press.current = current;
        }}
        onPointerMove={(event) => {
          const current = press.current;
          if (!current?.held) return;
          const inside =
            event.clientX >= current.zone.left &&
            event.clientX <= current.zone.right &&
            event.clientY >= current.zone.top &&
            event.clientY <= current.zone.bottom;
          setQuick(inside ? "held-sends" : "held-edits");
        }}
        onPointerUp={() => {
          const current = press.current;
          press.current = undefined;
          if (!current) return;
          clearTimeout(current.timer);
          if (!current.held) return;
          suppressClick.current = true;
          releaseQuick(quick === "held-edits" ? "edits" : "sends");
        }}
        onPointerCancel={() => {
          const current = press.current;
          press.current = undefined;
          if (!current) return;
          clearTimeout(current.timer);
          if (current.held) releaseQuick("edits");
        }}
        aria-label={
          state.status === "recording"
            ? "Finish dictation"
            : busy
              ? "Transcribing dictation"
              : "Dictate message"
        }
        title={
          state.error ??
          (state.status === "recording" ? "Finish dictation" : "Dictate message, or hold to dictate and send")
        }
        disabled={!hostId || (busy && !quick)}
        onClick={() => {
          if (suppressClick.current) {
            suppressClick.current = false;
            return;
          }
          if (state.status === "recording") execute((dictation) => dictation.finish());
          else {
            captureOwner();
            execute((dictation) => dictation.start());
          }
        }}
      >
        {state.status === "recording" ? <Square size={16} /> : <Mic size={18} />}
      </button>
      {(state.status === "recording" || busy) && (
        <button
          type="button"
          className="icon-button"
          aria-label="Cancel dictation"
          onClick={() => service.current?.cancel()}
        >
          <X size={14} />
        </button>
      )}
    </div>
  );
}

export function recordingDuration(milliseconds: number | undefined) {
  if (milliseconds === undefined) return undefined;
  const seconds = Math.max(0, Math.round(milliseconds / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

export function RecordingTiles() {
  const { saved, retrying, failures, retry, execute, state } = useDictation();
  const [deleting, setDeleting] = useState<SavedRecording>();
  if (!saved.length) return null;
  return (
    <>
      {saved.map((recording) => {
        const duration = recordingDuration(recording.durationMs);
        const failure = failures.get(recording.id);
        const transcribing = retrying === recording.id;
        const status = transcribing
          ? "Transcribing"
          : failure
            ? "Tap to retry"
            : recording.interrupted
              ? "Interrupted"
              : "Not transcribed";
        return (
          <div className={`attachment-tile recording-tile ${failure ? "failed" : ""}`} key={recording.id}>
            <button
              type="button"
              className="recording-open"
              disabled={transcribing || Boolean(retrying) || state.status === "recording"}
              aria-label={`Recording, ${duration ?? "unknown length"}, ${failure ? `Transcription failed, ${failure}` : status}`}
              title={failure}
              onClick={() => retry(recording.id)}
            >
              <AudioLines size={18} />
              <span>
                {duration ?? "Recording"}
                <small>{status}</small>
              </span>
            </button>
            <IconButton label="Delete recording" disabled={transcribing} onClick={() => setDeleting(recording)}>
              <X size={14} />
            </IconButton>
          </div>
        );
      })}
      {deleting && (
        <Dialog title="Delete this recording?" close={() => setDeleting(undefined)}>
          <p className="dialog-message">The audio is deleted and cannot be transcribed later.</p>
          <div className="dialog-actions">
            <button type="button" className="secondary" onClick={() => downloadRecording(deleting)}>
              Download
            </button>
            <button type="button" className="secondary" onClick={() => setDeleting(undefined)}>
              Cancel
            </button>
            <button
              type="button"
              className="primary destructive"
              onClick={() => {
                const id = deleting.id;
                setDeleting(undefined);
                execute((dictation) => dictation.discard(id));
              }}
            >
              Delete Recording
            </button>
          </div>
        </Dialog>
      )}
    </>
  );
}

function downloadRecording(recording: SavedRecording) {
  const url = URL.createObjectURL(recording.blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = `dictation-${recording.id}.${recording.blob.type.includes("mp4") ? "m4a" : "webm"}`;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

type QuickPhase = "held-sends" | "held-edits" | "sending" | "unsent";
const quickHints: Record<QuickPhase, string> = {
  "held-sends": "Release to send",
  "held-edits": "Release to edit",
  sending: "Sending…",
  unsent: "Not sent",
};

function DictationWaveform({ stream }: { stream: MediaStream }) {
  const canvas = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    const element = canvas.current;
    const context = element?.getContext("2d");
    if (!element || !context || typeof AudioContext === "undefined") return;
    const meter = new LevelMeter(stream);
    const levels = new Array<number>(28).fill(0);
    let frame = 0;
    let last = 0;
    const draw = (time: number) => {
      frame = requestAnimationFrame(draw);
      if (time - last < 33) return;
      last = time;
      levels.shift();
      levels.push(meter.level());
      const { width, height } = element;
      context.clearRect(0, 0, width, height);
      context.fillStyle = getComputedStyle(element).color;
      const step = width / levels.length;
      levels.forEach((level, index) => {
        const bar = Math.max(2, level * height);
        context.fillRect(index * step + 1, (height - bar) / 2, Math.max(1, step - 2), bar);
      });
    };
    frame = requestAnimationFrame(draw);
    return () => {
      cancelAnimationFrame(frame);
      meter.dispose();
    };
  }, [stream]);
  return <canvas ref={canvas} className="dictation-waveform" width={84} height={24} aria-hidden="true" />;
}

export function VoiceDialog({ conversation, close }: { conversation: Conversation; close(): void }) {
  const workspace = useWorkspace();
  const dialog = useRef<HTMLDialogElement>(null);
  const service = useRef<BrowserVoiceSession | undefined>(undefined);
  const [state, setState] = useState<VoiceState>({
    status: "idle",
    muted: false,
    liveUser: "",
    liveAssistant: "",
    transcript: [],
  });
  const [voices, setVoices] = useState<string[]>([]);
  const voice = effectiveVoice(workspace.preference("realtimeVoice.selectedVoice"), voices);
  const identity = addressKey(conversation.address);
  useEffect(() => {
    const element = dialog.current;
    element?.showModal();
    const session = new BrowserVoiceSession(workspace.featureTransport(conversation.address), setState);
    service.current = session;
    void session
      .listVoices()
      .then((catalog) => {
        if (service.current === session) setVoices(catalog);
      })
      .catch((error) => workspace.report(error));
    return () => {
      element?.close();
      if (service.current === session) service.current = undefined;
      void session.dispose().catch((error) => workspace.report(error));
    };
  }, [workspace, conversation.address]);
  const start = () => {
    const draft = workspace.getSnapshot().drafts.get(identity);
    const history: VoiceHistoryItem[] = [];
    for (const row of conversation.rows) {
      const item = row.entry.item;
      if (item.type === "userMessage")
        history.push({
          role: "user",
          text: item.content
            .filter((part) => part.type === "text")
            .map((part) => part.text)
            .join("\n"),
        });
      else if (item.type === "agentMessage") history.push({ role: "assistant", text: item.text });
    }
    void service.current
      ?.start({
        conversationThreadId: conversation.address.threadId,
        cwd: draft?.cwd ?? conversation.header.cwd,
        model: draft?.model || conversation.header.model || "",
        effort: draft?.effort ?? conversation.header.reasoningEffort,
        ...(voice ? { voice } : {}),
        initialItems: boundedVoiceHistory(history),
      })
      .catch((error) => workspace.report(error));
  };
  const active = !["idle", "failed"].includes(state.status);
  return (
    <dialog ref={dialog} className="dialog voice-dialog" onCancel={close}>
      <div className="dialog-header">
        <h2>Voice Mode</h2>
        <button type="button" className="icon-button" aria-label="Close Voice Mode" onClick={close}>
          <X size={19} />
        </button>
      </div>
      <div className={`voice-orb ${active ? "active" : ""}`}>
        <AudioLines size={42} />
      </div>
      <p className="voice-status" role="status">
        {state.status === "requestingMicrophone"
          ? "Requesting microphone"
          : state.status.charAt(0).toUpperCase() + state.status.slice(1)}
      </p>
      <p className="subtle">
        {conversation.header.name || conversation.header.preview.slice(0, 80) || "Current conversation"}
      </p>
      {state.error && <p className="error">{state.error}</p>}
      <label className="voice-picker">
        Voice
        <select
          value={voice}
          disabled={active || !voices.length}
          onChange={(event) => workspace.setPreference("realtimeVoice.selectedVoice", event.target.value)}
        >
          {voices.map((name) => (
            <option key={name} value={name}>
              {voiceTitle(name)}
            </option>
          ))}
        </select>
      </label>
      <div className="voice-controls">
        {active ? (
          <>
            <button
              type="button"
              aria-pressed={state.muted}
              onClick={() => service.current?.setMuted(!state.muted)}
            >
              {state.muted ? <MicOff size={18} /> : <Mic size={18} />}
              {state.muted ? "Unmute" : "Mute"}
            </button>
            <button
              type="button"
              onClick={() => void service.current?.resumePlayback().catch((error) => workspace.report(error))}
            >
              <Play size={17} />
              Play audio
            </button>
            <button
              type="button"
              className="primary"
              onClick={() => void service.current?.stop().catch((error) => workspace.report(error))}
            >
              <Square size={16} />
              End voice
            </button>
          </>
        ) : (
          <button type="button" className="primary" onClick={start}>
            <Mic size={18} />
            Start voice
          </button>
        )}
      </div>
      <div className="voice-transcript" aria-live="polite">
        {state.transcript.map((entry) => (
          <p key={entry.id} className={entry.role}>
            <strong>{entry.role === "user" ? "You" : "Assistant"}</strong>
            {entry.text}
          </p>
        ))}
        {state.liveUser && (
          <p className="user">
            <strong>You</strong>
            {state.liveUser}
          </p>
        )}
        {state.liveAssistant && (
          <p className="assistant">
            <strong>Assistant</strong>
            {state.liveAssistant}
          </p>
        )}
      </div>
    </dialog>
  );
}
