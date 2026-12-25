import { AudioLines, Check, Mic, MicOff, PhoneOff, Play, Square, Volume2, X } from "lucide-react";
import { createContext, type ReactNode, useCallback, useContext, useEffect, useRef, useState } from "react";
import { boundedVoiceHistory, type VoiceHistoryItem } from "../../platform/contracts";
import { BrowserDictation, type DictationState, type LocalDictationAudio } from "../../platform/dictation";
import { LevelMeter } from "../../platform/level-meter";
import type { SavedRecording } from "../../platform/recordings";
import { BrowserSpeechOutput, type SpeechOutputState } from "../../platform/speech";
import {
  BrowserVoiceSession,
  effectiveVoice,
  listVoices,
  type VoiceState,
  voiceTitle,
} from "../../platform/voice";
import { providerNames } from "../../protocol/agent-provider";
import { type Address, addressKey } from "../../protocol/boundary";
import { defaultTranscriptionModel } from "../../transcription-settings";
import type { Conversation } from "../../workspace/conversation-session";
import { Dialog } from "../design-system/dialog";
import { IconButton } from "../design-system/icon-button";
import { MenuItem } from "../design-system/menu";
import { saveBlob } from "../files/download";
import { effortLabel } from "../formatting";
import { useWorkspace } from "../workspace-context";
import { RecordingPlaybackProvider, useRecordingPlayback } from "./recording-player";

const SpeechContext = createContext<{
  state: SpeechOutputState;
  active?: string;
  speak(id: string, text: string): void;
}>({ state: { status: "idle" }, speak: () => undefined });

export function MediaProvider({ scope, ...props }: { scope: string; hostId?: string; children: ReactNode }) {
  return (
    <RecordingPlaybackProvider scope={scope}>
      <SpeechProvider {...props} />
    </RecordingPlaybackProvider>
  );
}

function SpeechProvider({ hostId, children }: { hostId?: string; children: ReactNode }) {
  const workspace = useWorkspace();
  const playback = useRecordingPlayback();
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
    playback.stop();
    setActive(id);
    void service.current?.speak(text).catch((error) => workspace.report(error));
  };
  return <SpeechContext.Provider value={{ state, active, speak }}>{children}</SpeechContext.Provider>;
}

export function SpeakMenuItem({ id, text }: { id: string; text: string }) {
  const speech = useContext(SpeechContext);
  const active = speech.active === id && ["speaking", "preparing"].includes(speech.state.status);
  return (
    <MenuItem
      icon={active ? <Square size={13} /> : <Volume2 size={15} />}
      onSelect={() => speech.speak(id, text)}
    >
      {active ? "Stop spoken reply" : "Read reply aloud"}
    </MenuItem>
  );
}

export function DictationProvider({ children }: { children: ReactNode }) {
  const workspace = useWorkspace();
  const hostId = workspace.selectedHost?.host.id;
  const selectedTarget = workspace.selectedHost?.target;
  const playback = useRecordingPlayback();
  const recentAudio = useRef(new Map<string, LocalDictationAudio>());
  const service = useVoiceCall().dictation;
  const owner = useRef<{ key?: string }>({});
  const [state, setState] = useState<DictationState>({ status: "idle" });
  const [saved, setSaved] = useState<SavedRecording[]>([]);
  const [retrying, setRetrying] = useState<string>();
  const [failures, setFailures] = useState<ReadonlyMap<string, string>>(new Map());
  const refresh = useCallback(
    async (dictation: BrowserDictation) => {
      const recordings = await dictation.recoveries();
      if (service.current === dictation) setSaved(recordings);
    },
    [service],
  );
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
      (text, everyone, audio, local) => {
        const key = capturedOwner.key;
        if (!key) throw new Error("The original dictation draft is unavailable; the recording was retained.");
        workspace.applyDictation(key, text, everyone, audio ? { ...audio, hostId } : undefined);
        if (audio && local && service.current === dictation) {
          const recent = recentAudio.current;
          recent.set(`${audio.uploadId}:${audio.sha256}`, local);
          let bytes = 0;
          for (const [id, capture] of [...recent].reverse()) {
            bytes += capture.blob.size;
            if (bytes > 32 * 1024 * 1024) recent.delete(id);
          }
        }
      },
      () => ({
        model: workspace.preference("transcription.model") ?? defaultTranscriptionModel,
        language: workspace.preference("transcription.language") ?? "automatic",
      }),
      {
        request: workspace.featureTransport(selectedTarget).request,
        supportsDictationAudio: () => workspace.supportsDictationAudio(selectedTarget),
        previewRecording: () => {
          const draft = workspace.draft;
          const mode = workspace
            .choices()
            .find(
              (choice) => choice.id === draft.model && choice.provider === draft.provider,
            )?.dictationInput;
          return (
            capturedOwner.key === workspace.draftKey &&
            workspace.supportsDictationAudio(selectedTarget) &&
            (mode === "direct" || mode === "file")
          );
        },
      },
    );
    service.current = dictation;
    const recent = recentAudio.current;
    void refresh(dictation).catch((error) => workspace.report(error));
    return () => {
      recent.clear();
      if (service.current === dictation) service.current = undefined;
      if (dictation.state.status === "recording" || dictation.state.status === "transcribing")
        void dictation
          .interrupt()
          .catch((error) => workspace.report(error))
          .finally(() => dictation.dispose());
      else dictation.dispose();
    };
  }, [hostId, selectedTarget, workspace, refresh, service]);
  const execute = (operation: (dictation: BrowserDictation) => Promise<unknown>) => {
    const dictation = service.current;
    if (!dictation) return;
    void operation(dictation)
      .catch((error) => workspace.report(error))
      .finally(() => void refresh(dictation).catch((error) => workspace.report(error)));
  };
  const captureOwner = () => {
    playback.stop();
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
        setFailures((current) =>
          new Map(current).set(id, error instanceof Error ? error.message : String(error)),
        ),
      )
      .finally(() => {
        setRetrying(undefined);
        void refresh(dictation).catch((error) => workspace.report(error));
      });
  };
  return (
    <DictationContext.Provider
      value={{
        hostId,
        owner,
        state,
        saved,
        recentAudio: recentAudio.current,
        retrying,
        failures,
        execute,
        captureOwner,
        retry,
        refresh,
      }}
    >
      {children}
    </DictationContext.Provider>
  );
}

type DictationValue = {
  hostId?: string;
  owner: { current: { key?: string } };
  state: DictationState;
  saved: SavedRecording[];
  recentAudio: ReadonlyMap<string, LocalDictationAudio>;
  retrying?: string;
  failures: ReadonlyMap<string, string>;
  execute(operation: (dictation: BrowserDictation) => Promise<unknown>): void;
  captureOwner(): void;
  retry(id: string): void;
  refresh(dictation: BrowserDictation): Promise<void>;
};
const DictationContext = createContext<DictationValue | undefined>(undefined);
export function useDictation() {
  const value = useContext(DictationContext);
  if (!value) throw new Error("Dictation controls need a DictationProvider");
  return value;
}

export function DictationControl() {
  const workspace = useWorkspace();
  const { hostId, owner, state, execute, captureOwner, refresh } = useDictation();
  const { dictation: service, preparing, call } = useVoiceCall();
  const inCall = preparing || !!call;
  const busy = state.status === "starting" || state.status === "transcribing";
  const [quick, setQuick] = useState<QuickPhase>();
  const press = useRef<{ timer: ReturnType<typeof setTimeout>; held: boolean; zone: DOMRect } | undefined>(
    undefined,
  );
  const suppressClick = useRef(false);
  const linger = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  useEffect(() => {
    if (inCall) setQuick(undefined);
    return () => {
      clearTimeout(press.current?.timer);
      press.current = undefined;
      clearTimeout(linger.current);
    };
  }, [inCall]);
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
      .then(async (delivered) => {
        if (!delivered || workspace.draftKey !== key) throw new Error("Not sent");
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
          if (inCall || !hostId || busy || state.status === "recording" || event.button !== 0) return;
          event.currentTarget.setPointerCapture(event.pointerId);
          const rect = event.currentTarget.getBoundingClientRect();
          const reach = 48;
          const zone = new DOMRect(
            rect.x - reach,
            rect.y - reach,
            rect.width + reach * 2,
            rect.height + reach * 2,
          );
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
          setTimeout(() => {
            suppressClick.current = false;
          });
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
        disabled={inCall || !hostId || (busy && !quick)}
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
        {state.status === "recording" ? <Check size={18} /> : <Mic size={18} />}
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
            <IconButton
              label="Delete recording"
              disabled={transcribing}
              onClick={() => setDeleting(recording)}
            >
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
  saveBlob(
    recording.blob,
    `dictation-${recording.id}.${recording.blob.type.includes("mp4") ? "m4a" : "webm"}`,
  );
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
  return (
    <span aria-hidden="true">
      <canvas ref={canvas} className="dictation-waveform" width={84} height={24} />
    </span>
  );
}

type VoiceCall = { session: BrowserVoiceSession; address: Address; provisional: boolean; connected: boolean };
type VoiceCallValue = {
  dictation: { current: BrowserDictation | undefined };
  call?: Address;
  state: VoiceState;
  preparing: boolean;
  presented: boolean;
  voices: string[];
  voice: string;
  open(): void;
  present(presented: boolean): void;
  end(): void;
  chooseVoice(voice: string): void;
  setMuted(muted: boolean): void;
  resumePlayback(): void;
};
const idleVoice: VoiceState = {
  status: "idle",
  muted: false,
  liveUser: "",
  liveAssistant: "",
  transcript: [],
};
const VoiceCallContext = createContext<VoiceCallValue | undefined>(undefined);
export function useVoiceCall() {
  const value = useContext(VoiceCallContext);
  if (!value) throw new Error("Voice Mode needs a VoiceCallProvider");
  return value;
}

function voiceHistory(conversation: Conversation) {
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
  return boundedVoiceHistory(history);
}

export function VoiceCallProvider({ children }: { children: ReactNode }) {
  const workspace = useWorkspace();
  const playback = useRecordingPlayback();
  const dictation = useRef<BrowserDictation | undefined>(undefined);
  const call = useRef<VoiceCall | undefined>(undefined);
  const attempt = useRef<object | undefined>(undefined);
  const [address, setAddress] = useState<Address>();
  const [state, setState] = useState<VoiceState>(idleVoice);
  const [preparing, setPreparing] = useState(false);
  const [presented, setPresented] = useState(false);
  const [voices, setVoices] = useState<string[]>([]);
  const voice = effectiveVoice(workspace.preference("realtimeVoice.selectedVoice"), voices);
  const finish = useCallback(
    (ending: VoiceCall) => {
      if (call.current !== ending) return;
      call.current = undefined;
      setAddress(undefined);
      setPresented(false);
      void ending.session.dispose().catch((error) => workspace.report(error));
      if (ending.provisional && !ending.connected)
        workspace.discardProvisionalVoiceConversation(ending.address);
    },
    [workspace],
  );
  useEffect(
    () => () => {
      const active = call.current;
      call.current = undefined;
      if (active) void active.session.dispose().catch(() => undefined);
    },
    [],
  );
  const open = () => {
    setPresented(true);
    if (call.current || attempt.current) return;
    playback.stop();
    const provisional = !workspace.selectedConversation;
    const current = {};
    attempt.current = current;
    setPreparing(true);
    setState(idleVoice);
    void (async () => {
      let started: VoiceCall | undefined;
      try {
        const key = workspace.draftKey;
        await dictation.current?.interrupt();
        if (attempt.current !== current) return;
        if (workspace.draftKey !== key) return setPresented(false);
        const conversation = await workspace.prepareVoiceConversation();
        if (attempt.current !== current) {
          if (provisional) workspace.discardProvisionalVoiceConversation(conversation.address);
          return;
        }
        const draft = workspace.getSnapshot().drafts.get(addressKey(conversation.address));
        const session = new BrowserVoiceSession(workspace.featureTransport(conversation.address), (next) => {
          if (call.current?.session !== session) return;
          setState(next);
          const current = call.current;
          if (next.status === "connected") current.connected = true;
          if (next.status === "idle" || (next.status === "failed" && !current.connected)) finish(current);
        });
        started = { session, address: conversation.address, provisional, connected: false };
        call.current = started;
        setAddress(conversation.address);
        const catalog = await listVoices(session.transport);
        if (call.current !== started) return;
        if (attempt.current !== current) return finish(started);
        setVoices(catalog);
        const chosen = effectiveVoice(workspace.preference("realtimeVoice.selectedVoice"), catalog);
        await session.start({
          conversationThreadId: conversation.address.threadId,
          cwd: draft?.cwd ?? conversation.header.cwd,
          model: draft?.model || conversation.header.model || "",
          effort: draft?.effort ?? conversation.header.reasoningEffort,
          ...(chosen ? { voice: chosen } : {}),
          initialItems: voiceHistory(conversation),
        });
      } catch (error) {
        workspace.report(error);
        if (started) finish(started);
        else setPresented(false);
      } finally {
        if (attempt.current === current) {
          attempt.current = undefined;
          setPreparing(false);
        }
      }
    })();
  };
  const value: VoiceCallValue = {
    dictation,
    call: address,
    state,
    preparing,
    presented,
    voices,
    voice,
    open,
    present: setPresented,
    end: () => {
      attempt.current = undefined;
      setPreparing(false);
      const active = call.current;
      if (!active) return setPresented(false);
      void active.session
        .stop()
        .catch((error) => workspace.report(error))
        .finally(() => finish(active));
    },
    chooseVoice: (next) => workspace.setPreference("realtimeVoice.selectedVoice", next),
    setMuted: (muted) => call.current?.session.setMuted(muted),
    resumePlayback: () =>
      void call.current?.session.resumePlayback().catch((error) => workspace.report(error)),
  };
  return <VoiceCallContext.Provider value={value}>{children}</VoiceCallContext.Provider>;
}

const voiceStatus = (state: VoiceState, preparing: boolean) =>
  preparing && state.status === "idle"
    ? "Connecting"
    : state.status === "requestingMicrophone"
      ? "Requesting microphone"
      : state.status.charAt(0).toUpperCase() + state.status.slice(1);

export function VoiceCallBar() {
  const voice = useVoiceCall();
  if (!voice.call || voice.presented) return null;
  return (
    <div className="voice-call-bar" role="status">
      <button type="button" className="voice-call-open" onClick={() => voice.present(true)}>
        <AudioLines size={16} />
        <span>Voice Mode · {voiceStatus(voice.state, voice.preparing)}</span>
      </button>
      <IconButton
        label={voice.state.muted ? "Unmute" : "Mute"}
        onClick={() => voice.setMuted(!voice.state.muted)}
      >
        {voice.state.muted ? <MicOff size={16} /> : <Mic size={16} />}
      </IconButton>
      <IconButton label="End voice" className="voice-end" onClick={() => voice.end()}>
        <PhoneOff size={14} />
      </IconButton>
    </div>
  );
}

export function VoicePanel() {
  const workspace = useWorkspace();
  const voice = useVoiceCall();
  if (!voice.presented) return null;
  const { state } = voice;
  const conversation = voice.call ? workspace.conversationAt(voice.call) : undefined;
  const shown =
    conversation &&
    workspace.selectedConversation &&
    addressKey(workspace.selectedConversation.address) === addressKey(conversation.address);
  const draft = workspace.draft;
  const choices = shown ? workspace.voiceChoices(conversation.address) : [];
  const choice = choices.find((entry) => entry.id === draft.model && entry.provider === draft.provider);
  return (
    <section className="voice-panel" aria-label="Voice Mode">
      <div className="dialog-header">
        <h2>Voice Mode</h2>
        <button
          type="button"
          className="icon-button"
          aria-label="Hide Voice Mode"
          title="Hide Voice Mode; the call continues"
          onClick={() => voice.present(false)}
        >
          <X size={19} />
        </button>
      </div>
      <div className={`voice-orb ${state.status === "connected" ? "active" : ""}`}>
        <AudioLines size={42} />
      </div>
      <p className="voice-status" role="status">
        {voiceStatus(state, voice.preparing)}
      </p>
      {conversation && (
        <p className="subtle">
          {conversation.header.name || conversation.header.preview.slice(0, 80) || "Current conversation"}
        </p>
      )}
      {state.error && <p className="error">{state.error}</p>}
      <div className="voice-settings">
        <label>
          Voice
          <select
            value={voice.voice}
            disabled={!voice.voices.length || (Boolean(voice.call) && state.status !== "idle")}
            onChange={(event) => voice.chooseVoice(event.target.value)}
          >
            {voice.voices.map((name) => (
              <option key={name} value={name}>
                {voiceTitle(name)}
              </option>
            ))}
          </select>
        </label>
        {shown ? (
          <>
            <label>
              Model
              <select
                value={choice ? `${choice.provider}:${choice.id}` : ""}
                onChange={(event) =>
                  void workspace
                    .chooseModel(
                      choices.find((entry) => `${entry.provider}:${entry.id}` === event.target.value),
                    )
                    .catch((error) => workspace.report(error))
                }
              >
                {!choice && <option value="">Choose model</option>}
                {choices.map((entry) => (
                  <option key={`${entry.provider}:${entry.id}`} value={`${entry.provider}:${entry.id}`}>
                    {choices.some((other) => other.provider !== entry.provider)
                      ? `${providerNames[entry.provider]} · ${entry.name}`
                      : entry.name}
                  </option>
                ))}
              </select>
            </label>
            <label>
              Reasoning
              <select
                value={draft.effort}
                disabled={!choice}
                onChange={(event) =>
                  void workspace.chooseReasoning(event.target.value).catch((error) => workspace.report(error))
                }
              >
                <option value="">Auto</option>
                {choice?.efforts.map((effort) => (
                  <option key={effort} value={effort}>
                    {effortLabel(effort)}
                  </option>
                ))}
              </select>
            </label>
            {choice?.fast && (
              <label>
                Speed
                <select
                  value={draft.serviceTier === "ultrafast" ? "ultrafast" : draft.fast ? "fast" : "standard"}
                  onChange={(event) =>
                    void workspace
                      .chooseSpeed(event.target.value as "standard" | "fast" | "ultrafast")
                      .catch((error) => workspace.report(error))
                  }
                >
                  <option value="standard">Standard</option>
                  <option value="fast">Fast</option>
                  {choice.ultrafast && <option value="ultrafast">Ultrafast</option>}
                </select>
              </label>
            )}
            <p className="voice-folder" title={conversation.header.cwd}>
              Folder · {conversation.header.cwd}
            </p>
          </>
        ) : (
          voice.call && <p className="subtle">Open the call’s conversation to change its settings.</p>
        )}
      </div>
      <div className="voice-controls">
        {voice.call ? (
          <>
            <button type="button" aria-pressed={state.muted} onClick={() => voice.setMuted(!state.muted)}>
              {state.muted ? <MicOff size={18} /> : <Mic size={18} />}
              {state.muted ? "Unmute" : "Mute"}
            </button>
            <button type="button" onClick={() => voice.resumePlayback()}>
              <Play size={17} />
              Play audio
            </button>
            <button type="button" className="primary" onClick={() => voice.end()}>
              <PhoneOff size={16} />
              End voice
            </button>
          </>
        ) : (
          <button type="button" className="primary" disabled={voice.preparing} onClick={() => voice.open()}>
            <Mic size={18} />
            {voice.preparing ? "Connecting…" : "Start voice"}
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
    </section>
  );
}
