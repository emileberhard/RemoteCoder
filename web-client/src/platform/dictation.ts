import { audioOnlyLabel, type DictationReference, dictationReference } from "../protocol/boundary";
import type { TranscriptionSettings } from "../transcription-settings";
import { canceled, errorMessage, type FeatureTransport, isCanceled, record } from "./contracts";
import { dictationSampleRate, maximumRecordingMilliseconds } from "./dictation-limits";
import { waveformPeaks } from "./dictation-playback";
import { BrowserRecordingStore, type RecordingStore, type SavedRecording } from "./recordings";
import { decodeMono, pcm16WAV, type TranscriptionOptions, transcribeRecording } from "./transcription";
import { BrowserUploadService } from "./uploads";

export type DictationState = {
  status: "idle" | "starting" | "recording" | "transcribing" | "failed";
  error?: string;
  recording?: LocalDictationAudio;
};

export type DictationOptions = TranscriptionOptions & {
  store?: RecordingStore;
  capture?: () => Promise<MediaStream>;
  recorder?: (stream: MediaStream, options: MediaRecorderOptions) => MediaRecorder;
  request?: FeatureTransport["request"];
  uploadDictation?: (
    file: File,
    options: { signal?: AbortSignal },
  ) => Promise<
    Omit<Awaited<ReturnType<BrowserUploadService["uploadDictation"]>>, "uploadId"> & { uploadId?: string }
  >;
  supportsDictationAudio?: () => boolean;
  previewRecording?: () => boolean;
};

const maximumRecordingBytes = 32 * 1024 * 1024;

type Capture = {
  recorder: MediaRecorder;
  stream: MediaStream;
  result: Promise<Blob>;
  settings: TranscriptionSettings;
  limit: ReturnType<typeof setTimeout>;
  startedAt: number;
  interrupted: boolean;
  stopping: boolean;
};

export type LocalDictationAudio = Readonly<{
  id: string;
  blob: Blob;
  durationMs?: number;
  levels?: number[];
}>;

type CapturedAudio = DictationReference & { directOnly?: true };

export class BrowserDictation {
  private generation = 0;
  private capture?: Capture;
  private transcription?: AbortController;
  private finishing?: { capture: Capture; operation: Promise<boolean> };
  private unsaved?: SavedRecording;
  private pendingSave?: Promise<void>;
  private retired = false;
  private readonly store: RecordingStore;
  state: DictationState = { status: "idle" };

  constructor(
    readonly hostId: string,
    private readonly onState: (state: DictationState) => void,
    private readonly onTranscript: (
      text: string,
      everyone?: string,
      audio?: CapturedAudio,
      local?: LocalDictationAudio,
    ) => void | Promise<void>,
    private readonly settings: () => TranscriptionSettings,
    private readonly options: DictationOptions = {},
  ) {
    this.store = options.store ?? new BrowserRecordingStore();
  }

  private publish(state: DictationState) {
    this.state = state;
    if (!this.retired) this.onState(state);
  }

  async start(): Promise<void> {
    if (this.retired) throw new Error("Dictation has been retired");
    if (this.state.status !== "idle" && this.state.status !== "failed")
      throw new Error("Dictation is already active");
    this.cancel();
    const generation = this.generation;
    const settings = this.settings();
    this.publish({ status: "starting" });
    let acquiredStream: MediaStream | undefined;
    try {
      const stream = await (
        this.options.capture ??
        (() => {
          if (!navigator.mediaDevices?.getUserMedia)
            throw new Error("Microphone capture requires HTTPS or localhost");
          return navigator.mediaDevices.getUserMedia({
            audio: {
              channelCount: 1,
              echoCancellation: false,
              noiseSuppression: false,
              autoGainControl: false,
            },
          });
        })
      )();
      acquiredStream = stream;
      if (generation !== this.generation || this.retired) {
        for (const track of stream.getTracks()) track.stop();
        throw canceled();
      }
      const mime = ["audio/webm;codecs=opus", "audio/mp4", "audio/ogg;codecs=opus"].find(
        (value) => typeof MediaRecorder !== "undefined" && MediaRecorder.isTypeSupported(value),
      );
      const recorder = (this.options.recorder ?? ((source, options) => new MediaRecorder(source, options)))(
        stream,
        { ...(mime ? { mimeType: mime } : {}), audioBitsPerSecond: 64000 },
      );
      const chunks: Blob[] = [];
      let bytes = 0;
      const stopAtLimit = () => void this.interrupt().catch(() => undefined);
      const result = new Promise<Blob>((resolve, reject) => {
        recorder.ondataavailable = (event) => {
          if (!event.data.size) return;
          chunks.push(event.data);
          bytes += event.data.size;
          if (bytes > maximumRecordingBytes) stopAtLimit();
        };
        recorder.onerror = () => reject(new Error("The browser could not record microphone audio"));
        recorder.onstop = () => {
          if (!capture.stopping) capture.interrupted = true;
          for (const track of stream.getTracks()) track.stop();
          resolve(new Blob(chunks, { type: recorder.mimeType || "audio/webm" }));
        };
      });
      void result.catch(() => undefined);
      const limit = setTimeout(stopAtLimit, maximumRecordingMilliseconds);
      const capture: Capture = {
        recorder,
        stream,
        result,
        settings,
        limit,
        startedAt: Date.now(),
        interrupted: false,
        stopping: false,
      };
      this.capture = capture;
      for (const track of stream.getAudioTracks())
        track.addEventListener("ended", () => {
          if (this.capture === capture) void this.interrupt().catch(() => undefined);
        });
      recorder.start(1000);
      this.publish({ status: "recording" });
    } catch (error) {
      for (const track of acquiredStream?.getTracks() ?? []) track.stop();
      const failed = this.capture;
      if (failed && failed.stream === acquiredStream) {
        clearTimeout(failed.limit);
        this.capture = undefined;
      }
      if (generation !== this.generation || this.retired || isCanceled(error)) return;
      this.publish({ status: "failed", error: errorMessage(error) });
      throw error;
    }
  }

  get liveStream(): MediaStream | undefined {
    return this.capture?.stream;
  }

  interrupt(): Promise<boolean> {
    if (this.state.status === "starting") this.cancel();
    if (this.capture && !this.capture.stopping) this.capture.interrupted = true;
    return this.finish();
  }

  finish(): Promise<boolean> {
    const capture = this.capture;
    const current = this.finishing;
    if (current && (!capture || current.capture === capture)) return current.operation;
    if (!capture) return Promise.resolve(false);
    const finishing = { capture, operation: this.finishCapture(capture, this.generation) };
    this.finishing = finishing;
    void finishing.operation
      .finally(() => {
        if (this.finishing === finishing) this.finishing = undefined;
      })
      .catch(() => undefined);
    return finishing.operation;
  }

  private async finishCapture(capture: Capture, generation: number): Promise<boolean> {
    this.publish({ status: "transcribing" });
    try {
      clearTimeout(capture.limit);
      capture.stopping = true;
      if (capture.recorder.state !== "inactive") capture.recorder.stop();
      const blob = await capture.result;
      if (this.capture === capture) this.capture = undefined;
      if (generation !== this.generation || this.retired) return false;
      if (!blob.size) throw new Error("The microphone recording was empty");
      const recording: SavedRecording = {
        id: crypto.randomUUID(),
        hostId: this.hostId,
        createdAt: Date.now(),
        durationMs: Date.now() - capture.startedAt,
        interrupted: capture.interrupted,
        blob,
      };
      this.unsaved = recording;
      this.publishPreview(recording);
      const save = this.store.save(recording);
      this.pendingSave = save;
      try {
        await save;
      } finally {
        if (this.pendingSave === save) this.pendingSave = undefined;
      }
      if (this.unsaved === recording) this.unsaved = undefined;
      if (generation !== this.generation || this.retired) return false;
      return await this.transcribe(recording, capture.settings, generation);
    } catch (error) {
      if (generation !== this.generation || this.retired || isCanceled(error)) return false;
      this.publish({ status: "failed", error: errorMessage(error) });
      throw error;
    }
  }

  private publishPreview(recording: SavedRecording, levels?: number[], durationMs = recording.durationMs) {
    const preview = !recording.interrupted && this.options.previewRecording?.();
    this.publish({
      status: "transcribing",
      recording: preview ? { id: recording.id, blob: recording.blob, durationMs, levels } : undefined,
    });
  }

  private async transcribe(
    recording: SavedRecording,
    settings: TranscriptionSettings,
    generation: number,
  ): Promise<boolean> {
    const controller = new AbortController();
    this.transcription = controller;
    this.publishPreview(recording);
    try {
      let text: string;
      let reference: DictationReference | undefined;
      let fileEligible = false;
      let everyone: string | undefined;
      try {
        if (!this.options.request) throw new Error("No host transport");
        const samples = await (this.options.decode ?? decodeMono)(recording.blob, dictationSampleRate);
        controller.signal.throwIfAborted();
        const durationMs = Math.ceil((samples.length * 1000) / dictationSampleRate);
        if (durationMs < 1 || durationMs > maximumRecordingMilliseconds)
          throw new Error("The recording duration is outside the host limit");
        const file = new File([pcm16WAV(samples, dictationSampleRate)], "dictation.wav", {
          type: "audio/wav",
        });
        if (this.state.recording)
          this.publishPreview({ ...recording, blob: file }, waveformPeaks(samples), durationMs);
        const uploader = new BrowserUploadService(this.hostId);
        let uploaded: Awaited<ReturnType<NonNullable<DictationOptions["uploadDictation"]>>>;
        try {
          const upload = this.options.uploadDictation ?? uploader.uploadDictation.bind(uploader);
          uploaded = await upload(file, { signal: controller.signal });
        } finally {
          uploader.dispose();
        }
        if (recording.interrupted === false && this.options.supportsDictationAudio?.())
          reference = dictationReference(uploaded);
        const result = await this.options.request(
          "dictation/transcribe",
          { path: uploaded.path, durationMs },
          {
            signal: controller.signal,
            timeout: durationMs + 125_000,
          },
        );
        const reply = record(result);
        if (typeof reply.text !== "string") throw new Error("Missing dictation transcript");
        text = reply.text;
        everyone = typeof reply.everyone === "string" ? reply.everyone : undefined;
        fileEligible = reply.audioEligible === true;
      } catch (error) {
        if (controller.signal.aborted) throw error;
        text = await transcribeRecording(
          this.hostId,
          recording.blob,
          settings,
          controller.signal,
          this.options,
        );
      }
      if (generation !== this.generation || this.retired) return false;
      const audio: CapturedAudio | undefined =
        reference && !fileEligible ? { ...reference, directOnly: true } : reference;
      const spoke = Boolean(text.trim());
      if (audio && !spoke) await this.onTranscript(audioOnlyLabel, everyone, audio, this.state.recording);
      else if (spoke || everyone) await this.onTranscript(text, everyone, audio, this.state.recording);
      if (generation !== this.generation || this.retired) return spoke;
      await this.store.remove(recording.id);
      if (this.unsaved?.id === recording.id) this.unsaved = undefined;
      if (generation === this.generation && !this.retired) this.publish({ status: "idle" });
      return spoke;
    } finally {
      if (this.transcription === controller) this.transcription = undefined;
    }
  }

  async recoveries(): Promise<SavedRecording[]> {
    const saved = await this.store.list(this.hostId);
    return this.unsaved && !saved.some((item) => item.id === this.unsaved?.id)
      ? [this.unsaved, ...saved]
      : saved;
  }

  async retry(id: string): Promise<void> {
    if (this.retired || this.capture || this.transcription || this.state.status === "transcribing")
      throw new Error("Finish the active dictation first");
    const requestedGeneration = this.generation;
    const recording = (await this.recoveries()).find((item) => item.id === id);
    if (requestedGeneration !== this.generation || this.retired) return;
    if (!recording) throw new Error("The saved recording is unavailable");
    const generation = ++this.generation;
    try {
      await this.transcribe(recording, this.settings(), generation);
    } catch (error) {
      if (generation === this.generation && !this.retired && !isCanceled(error)) {
        this.publish({ status: "failed", error: errorMessage(error) });
        throw error;
      }
    }
  }

  async discardFinishing(id: string) {
    if (this.state.recording?.id !== id) return;
    const save = this.pendingSave;
    this.cancel();
    await save?.catch(() => undefined);
    await this.store.remove(id);
    if (this.unsaved?.id === id) this.unsaved = undefined;
  }

  async discard(id: string): Promise<void> {
    if (this.transcription) throw new Error("Finish the active dictation before discarding a recording");
    await this.store.remove(id);
    if (this.unsaved?.id === id) this.unsaved = undefined;
  }

  cancel(): void {
    this.generation += 1;
    this.transcription?.abort();
    this.transcription = undefined;
    const capture = this.capture;
    this.capture = undefined;
    if (capture) {
      clearTimeout(capture.limit);
      if (capture.recorder.state !== "inactive") capture.recorder.stop();
      for (const track of capture.stream.getTracks()) track.stop();
    }
    this.publish({ status: "idle" });
  }

  dispose(): void {
    this.cancel();
    this.retired = true;
    if (this.store instanceof BrowserRecordingStore) this.store.dispose();
  }
}
