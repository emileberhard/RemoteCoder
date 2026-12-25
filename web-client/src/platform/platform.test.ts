import { describe, expect, test } from "bun:test";
import { deferred } from "../../tests/fixtures/workspace";
import type { Frame } from "../protocol/boundary";
import type { TranscriptionSettings } from "../transcription-settings";
import type { FeatureTransport, VoiceContext } from "./contracts";
import { BrowserDictation, type DictationOptions } from "./dictation";
import type { RecordingStore, SavedRecording } from "./recordings";
import { decodePCM16 } from "./speech";
import { transcribeRecording } from "./transcription";
import { BrowserVoiceSession, type VoiceEnvironment } from "./voice";

async function settle() {
  for (let index = 0; index < 12; index += 1) await Promise.resolve();
}

function mediaStream() {
  let stops = 0;
  const ended: (() => void)[] = [];
  const track = {
    enabled: true,
    stop: () => {
      stops += 1;
    },
    addEventListener: (type: string, listener: () => void) => {
      if (type === "ended") ended.push(listener);
    },
  };
  const stream = { getTracks: () => [track], getAudioTracks: () => [track] } as unknown as MediaStream;
  return {
    stream,
    stops: () => stops,
    end: () => {
      for (const listener of ended) listener();
    },
  };
}

function voiceHarness(capture: () => Promise<MediaStream>, request: FeatureTransport["request"]) {
  let listener: (frame: Frame) => void = () => undefined;
  let peers = 0;
  let closed = false;
  let answer: RTCSessionDescriptionInit | undefined;
  const peer = {
    ontrack: null,
    onconnectionstatechange: null,
    connectionState: "new",
    addTrack: () => undefined,
    createOffer: async () => ({ type: "offer", sdp: "v=0\r\no=browser-offer\r\n" }),
    setLocalDescription: async () => undefined,
    setRemoteDescription: async (description: RTCSessionDescriptionInit) => {
      answer = description;
    },
    close: () => {
      closed = true;
    },
  };
  const environment: VoiceEnvironment = {
    capture,
    peer: () => {
      peers += 1;
      return peer as unknown as RTCPeerConnection;
    },
    audio: () =>
      ({
        pause: () => undefined,
        play: async () => undefined,
        srcObject: null,
        autoplay: false,
      }) as unknown as HTMLAudioElement,
    id: () => "call-1",
  };
  const transport: FeatureTransport = {
    hostId: "host-1",
    hostName: "Mac mini",
    request,
    subscribe: (receive) => {
      listener = receive;
      return () => {
        listener = () => undefined;
      };
    },
  };
  const service = new BrowserVoiceSession(transport, () => undefined, environment);
  return {
    service,
    emit: (frame: Frame) => listener(frame),
    peers: () => peers,
    closed: () => closed,
    answer: () => answer,
  };
}

const voiceContext: VoiceContext = {
  conversationThreadId: "conversation-1",
  cwd: "/tmp",
  model: "gpt-6.1-sol",
  initialItems: [{ role: "user", text: "Continue this exact conversation" }],
};

const scribe = (): TranscriptionSettings => ({ model: "elevenLabsScribeV2", language: "automatic" });

class MemoryRecordings implements RecordingStore {
  readonly saved = new Map<string, SavedRecording>();
  async save(recording: SavedRecording) {
    this.saved.set(recording.id, recording);
  }
  async list(hostId: string) {
    return [...this.saved.values()].filter((recording) => recording.hostId === hostId);
  }
  async remove(id: string) {
    this.saved.delete(id);
  }
}

function recorder(): MediaRecorder {
  const value = {
    state: "inactive",
    mimeType: "audio/webm",
    ondataavailable: undefined as ((event: { data: Blob }) => void) | undefined,
    onstop: undefined as (() => void) | undefined,
    onerror: undefined,
    start: () => {
      value.state = "recording";
    },
    stop: () => {
      value.state = "inactive";
      queueMicrotask(() => {
        value.ondataavailable?.({ data: new Blob(["recorded microphone audio"], { type: "audio/webm" }) });
        value.onstop?.();
      });
    },
  };
  return value as unknown as MediaRecorder;
}

function dictation(
  options: DictationOptions = {},
  deliver: ConstructorParameters<typeof BrowserDictation>[2] = () => undefined,
  settings = scribe,
) {
  return new BrowserDictation("host-1", () => undefined, deliver, settings, {
    store: new MemoryRecordings(),
    capture: async () => mediaStream().stream,
    recorder,
    decode: async () => new Float32Array(16_000),
    uploadDictation: async (file) => ({ path: "/upload.wav", bytes: file.size, sha256: "digest" }),
    ...options,
  });
}

describe("browser speech service ownership", () => {
  test("ending during microphone permission closes a late stream without starting remote work", async () => {
    const capture = deferred<MediaStream>();
    const media = mediaStream();
    const methods: string[] = [];
    const harness = voiceHarness(
      () => capture.promise,
      async (method) => {
        methods.push(method);
        return {};
      },
    );
    const startup = harness.service.start(voiceContext);
    await settle();
    expect(harness.service.state.status).toBe("requestingMicrophone");
    await harness.service.stop();
    expect(harness.service.state.status).toBe("idle");
    capture.resolve(media.stream);
    await startup;
    expect(media.stops()).toBe(1);
    expect(harness.peers()).toBe(0);
    expect(methods).toEqual([]);
  });

  test("accepts SDP before the start acknowledgement and keeps transcripts on the exact realtime thread", async () => {
    const media = mediaStream();
    const harness = voiceHarness(
      async () => media.stream,
      async (method) => {
        if (method === "voice/session/start") {
          harness.emit({
            method: "thread/realtime/sdp",
            params: { threadId: "realtime-1", sdp: "v=0\r\no=remote-answer\r\n" },
          });
          return { realtimeThreadId: "realtime-1", model: "gpt-6.1-sol", effort: "high" };
        }
        return {};
      },
    );
    await harness.service.start(voiceContext);
    expect(harness.answer()).toEqual({ type: "answer", sdp: "v=0\r\no=remote-answer\r\n" });
    harness.emit({
      method: "thread/realtime/transcript/done",
      params: { threadId: "other-thread", role: "user", text: "Wrong conversation" },
    });
    harness.emit({
      method: "thread/realtime/transcript/done",
      params: { threadId: "realtime-1", role: "assistant", text: "Ready to continue" },
    });
    expect(harness.service.state.transcript.map((entry) => entry.text)).toEqual(["Ready to continue"]);
    harness.emit({
      method: "thread/realtime/error",
      params: { threadId: "realtime-1", message: "Speech unconfirmed", terminal: false },
    });
    expect(harness.closed()).toBe(false);
    harness.emit({
      method: "thread/realtime/closed",
      params: { threadId: "realtime-1", providerClosed: true, reason: "transport_closed" },
    });
    await settle();
    expect(harness.closed()).toBe(true);
    expect(media.stops()).toBe(1);
  });

  test("hangup during remote start cleans up an accepted late session without reactivating audio", async () => {
    const media = mediaStream();
    const accepted = deferred<unknown>();
    const methods: string[] = [];
    const harness = voiceHarness(
      async () => media.stream,
      async (method) => {
        methods.push(method);
        return method === "voice/session/start" ? accepted.promise : {};
      },
    );
    const startup = harness.service.start(voiceContext);
    await settle();
    expect(methods).toEqual(["voice/session/start"]);
    const stopping = harness.service.stop();
    expect(harness.closed()).toBe(true);
    expect(media.stops()).toBe(1);
    accepted.resolve({ realtimeThreadId: "late-realtime", model: "gpt-6.1-sol", effort: null });
    await Promise.all([startup, stopping]);
    expect(methods).toEqual(["voice/session/start", "voice/session/stop"]);
    expect(harness.service.state.status).toBe("idle");
    expect(harness.service.state.realtimeThreadId).toBeUndefined();
  });

  test("a failed transcription retains the audio and a successful retry delivers it once", async () => {
    const media = mediaStream();
    const texts: string[] = [];
    let attempts = 0;
    const service = dictation(
      {
        capture: async () => media.stream,
        fetch: async () => {
          attempts += 1;
          return attempts === 1
            ? new Response(JSON.stringify({ error: { message: "Provider unavailable" } }), { status: 502 })
            : new Response(JSON.stringify({ text: "Recovered dictation" }));
        },
      },
      (text) => void texts.push(text),
    );
    await service.start();
    await expect(service.finish()).rejects.toThrow("Provider unavailable");
    const saved = await service.recoveries();
    expect(saved).toHaveLength(1);
    expect(await saved[0]?.blob.text()).toBe("recorded microphone audio");
    const id = saved[0]?.id;
    if (!id) throw new Error("Missing saved recording");
    await service.retry(id);
    expect(texts).toEqual(["Recovered dictation"]);
    expect(await service.recoveries()).toEqual([]);
    expect(media.stops()).toBe(1);
    service.dispose();
  });

  test("a recording whose microphone ends is saved as interrupted with its length", async () => {
    const media = mediaStream();
    const service = dictation({
      capture: async () => media.stream,
      fetch: async () =>
        new Response(JSON.stringify({ error: { message: "Provider unavailable" } }), { status: 502 }),
    });
    await service.start();
    media.end();
    await settle();
    await service.finish().catch(() => undefined);
    const [saved] = await service.recoveries();
    expect(saved?.interrupted).toBe(true);
    expect(saved?.durationMs).toBeGreaterThanOrEqual(0);
    service.dispose();
  });

  test("host dictation uploads PCM audio and requests the selected host with its duration", async () => {
    const texts: string[] = [];
    const requests: unknown[] = [];
    let uploaded: File | undefined;
    const service = dictation(
      {
        decode: async () => new Float32Array(32_000),
        uploadDictation: async (file) => {
          uploaded = file;
          return { path: "/uploads/recording.wav", bytes: file.size, sha256: "digest" };
        },
        request: async (method, params, options) => {
          requests.push({ method, params, timeout: options?.timeout });
          return { text: "Filtered words", model: "model" };
        },
      },
      (text) => void texts.push(text),
    );
    await service.start();
    await service.finish();
    expect(uploaded?.type).toBe("audio/wav");
    expect(uploaded?.size).toBe(64_044);
    expect(requests).toEqual([
      {
        method: "dictation/transcribe",
        params: { path: "/uploads/recording.wav", durationMs: 2000 },
        timeout: 127_000,
      },
    ]);
    expect(texts).toEqual(["Filtered words"]);
    expect(await service.recoveries()).toEqual([]);
    service.dispose();
  });

  test.each([
    { approve: true, negotiate: true, interrupted: false, receivesAudio: true },
    { approve: false, negotiate: true, interrupted: false, receivesAudio: true },
    { approve: false, negotiate: true, interrupted: true, receivesAudio: false },
    { approve: undefined, negotiate: true, interrupted: false, receivesAudio: true },
    { approve: true, negotiate: false, interrupted: false, receivesAudio: false },
    { approve: true, negotiate: true, interrupted: true, receivesAudio: false },
  ])(
    "retains a complete host clip for direct audio independently of file eligibility %#",
    async ({ approve, negotiate, interrupted, receivesAudio }) => {
      const reference = { uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c", sha256: "2".repeat(64) };
      const transcripts: unknown[] = [];
      const service = dictation(
        {
          uploadDictation: async (file) => ({ path: "/upload.wav", bytes: file.size, ...reference }),
          request: async () => ({ text: "Display words", audioEligible: approve }),
          supportsDictationAudio: () => negotiate,
        },
        (text, _everyone, audio) => void transcripts.push({ text, audio }),
      );
      await service.start();
      await (interrupted ? service.interrupt() : service.finish());
      const audio = approve ? reference : { ...reference, directOnly: true };
      expect(transcripts).toEqual([{ text: "Display words", audio: receivesAudio ? audio : undefined }]);
      expect(await service.recoveries()).toEqual([]);
      service.dispose();
    },
  );

  test("Stop exposes the actual capture before transcription and removing it fences a late result", async () => {
    const response = deferred<unknown>();
    const started = deferred<void>();
    const transcripts: string[] = [];
    const service = dictation(
      {
        previewRecording: () => true,
        decode: async () => new Float32Array(16_000).fill(0.25),
        request: async () => {
          started.resolve();
          return response.promise;
        },
      },
      (text) => void transcripts.push(text),
    );
    await service.start();
    const finished = service.finish();
    await started.promise;
    const preview = service.state.recording;
    if (!preview) throw new Error("Recording was not available while transcribing");
    expect(preview.blob.type).toBe("audio/wav");
    expect(await preview.blob.slice(0, 4).text()).toBe("RIFF");
    expect(preview.levels).toHaveLength(64);
    expect(preview.levels?.[40]).toBe(0.25);
    await service.discardFinishing(preview.id);
    response.resolve({ text: "Late transcript" });
    expect(await finished).toBe(false);
    expect(transcripts).toEqual([]);
    expect(await service.recoveries()).toEqual([]);
    service.dispose();
  });

  test("finish reports only the user's own words while filtered results still reach the draft", async () => {
    const delivered: [string, string | undefined][] = [];
    let relayCalls = 0;
    const replying = (reply: Record<string, unknown>, audio = true) =>
      dictation(
        {
          uploadDictation: async (file) => ({
            path: "/upload.wav",
            bytes: file.size,
            uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
            sha256: "2".repeat(64),
          }),
          request: async () => reply,
          supportsDictationAudio: () => audio,
          fetch: async () => {
            relayCalls += 1;
            return new Response(JSON.stringify({ text: "Everyone's speech" }));
          },
        },
        (text, everyone) => void delivered.push([text, everyone]),
      );
    const filtered = replying({ text: "", everyone: "only the others", model: "batch" });
    await filtered.start();
    expect(await filtered.finish()).toBe(false);
    expect(delivered).toEqual([["[Audio recording — no transcript]", "only the others"]]);
    filtered.dispose();
    const silent = replying({ text: "", model: "batch" });
    await silent.start();
    expect(await silent.finish()).toBe(false);
    expect(delivered).toHaveLength(2);
    silent.dispose();
    const empty = replying({ text: "", model: "batch" }, false);
    await empty.start();
    expect(await empty.finish()).toBe(false);
    expect(delivered).toHaveLength(2);
    expect(relayCalls).toBe(0);
    expect(await empty.recoveries()).toHaveLength(1);
    expect(empty.state.status).toBe("idle");
    empty.dispose();
    const interrupted = replying({ text: "", audioEligible: true });
    await interrupted.start();
    expect(await interrupted.interrupt()).toBe(false);
    expect(await interrupted.recoveries()).toHaveLength(1);
    interrupted.dispose();
    const cancelled = replying({ text: "words", model: "batch" });
    await cancelled.start();
    const finishing = cancelled.finish();
    cancelled.cancel();
    expect(await finishing).toBe(false);
    expect(delivered).toHaveLength(2);
    cancelled.dispose();
    const whisper = replying({ text: "  ", audioEligible: true });
    await whisper.start();
    expect(await whisper.finish()).toBe(false);
    expect(delivered.at(-1)).toEqual(["[Audio recording — no transcript]", undefined]);
    whisper.dispose();
  });

  test.each([
    { path: "host", saves: true },
    { path: "host", saves: false },
    { path: "relay", saves: true },
    { path: "relay", saves: false },
  ])("$path dictation keeps its audio until the draft is saved: $saves", async ({ path, saves }) => {
    const flush = deferred<void>();
    const started = deferred<void>();
    const texts: string[] = [];
    const service = dictation(
      {
        request: async () => {
          if (path === "relay") throw new Error("No host");
          return { text: "host words", model: "batch" };
        },
        fetch: async () => new Response(JSON.stringify({ text: "relay words" })),
      },
      async (text) => {
        texts.push(text);
        started.resolve();
        await flush.promise;
        if (!saves) throw new Error("Draft storage unavailable");
      },
    );
    await service.start();
    const finishing = service.finish();
    await started.promise;
    expect(texts).toEqual([`${path} words`]);
    expect(await service.recoveries()).toHaveLength(1);
    flush.resolve();
    if (saves) await finishing;
    else await expect(finishing).rejects.toThrow("Draft storage unavailable");
    expect(await service.recoveries()).toHaveLength(saves ? 0 : 1);
    expect(service.state.status).toBe(saves ? "idle" : "failed");
    service.dispose();
  });

  test.each(["decode", "upload", "unknown", "malformed"])(
    "host failure %s falls back with the original recording",
    async (failure) => {
      const texts: string[] = [];
      let relayBody: FormData | undefined;
      const reference = { uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c", sha256: "2".repeat(64) };
      let clip: unknown;
      const service = dictation(
        {
          decode: async () => {
            if (failure === "decode") throw new Error("decode failed");
            return new Float32Array(16_000);
          },
          uploadDictation: async (file) => {
            if (failure === "upload") throw new Error("upload failed");
            return { path: "/upload.wav", bytes: file.size, ...reference };
          },
          supportsDictationAudio: () => true,
          request: async () => {
            if (failure === "malformed") return {};
            throw new Error(failure);
          },
          fetch: async (_input, init) => {
            if (!(init?.body instanceof FormData)) throw new Error("Expected relay multipart body");
            relayBody = init.body;
            return new Response(JSON.stringify({ text: "Relay words" }));
          },
        },
        (text, _everyone, audio) => {
          texts.push(text);
          clip = audio;
        },
      );
      await service.start();
      await service.finish();
      const original = relayBody?.get("file");
      if (!(original instanceof Blob)) throw new Error("Missing relay recording");
      expect(await original.text()).toBe("recorded microphone audio");
      expect(texts).toEqual(["Relay words"]);
      expect(clip).toEqual(
        failure === "decode" || failure === "upload" ? undefined : { ...reference, directOnly: true },
      );
      service.dispose();
    },
  );

  test("canceling a pending transcription fences late text and retains the saved recording", async () => {
    const store = new MemoryRecordings();
    const response = deferred<Response>();
    const texts: string[] = [];
    const service = dictation({ store, fetch: () => response.promise }, (text) => void texts.push(text));
    await service.start();
    const finishing = service.finish();
    await settle();
    expect(store.saved.size).toBe(1);
    service.cancel();
    response.resolve(new Response(JSON.stringify({ text: "Late text from the previous draft" })));
    await finishing;
    expect(texts).toEqual([]);
    expect((await service.recoveries()).length).toBe(1);
    expect(service.state.status).toBe("idle");
    service.dispose();
  });

  test("stopping a new recording is not swallowed by a canceled recording's pending finish", async () => {
    const decoding = deferred<Float32Array>();
    const recorders: MediaRecorder[] = [];
    const service = dictation(
      {
        recorder: () => {
          const created = recorder();
          recorders.push(created);
          return created;
        },
        decode: () => decoding.promise,
        fetch: async () => new Response(JSON.stringify({ combinedPhrases: [{ text: "Hej" }] })),
      },
      undefined,
      () => ({ model: "azureMAITranscribe2", language: "automatic" }),
    );
    await service.start();
    const first = service.finish();
    await settle();
    service.cancel();
    await service.start();
    const second = service.finish();
    expect(recorders[1]?.state).toBe("inactive");
    decoding.resolve(new Float32Array([0]));
    await Promise.all([first, second]);
    service.dispose();
  });

  test("a recording that outgrows the byte ceiling stops and is transcribed", async () => {
    const texts: string[] = [];
    let active: MediaRecorder | undefined;
    const service = dictation(
      {
        recorder: () => {
          const created = recorder();
          active = created;
          return created;
        },
        fetch: async () => new Response(JSON.stringify({ text: "Long dictation" })),
      },
      (text) => void texts.push(text),
    );
    await service.start();
    const oversized = { data: new Blob([new Uint8Array(32 * 1024 * 1024 + 1)]) } as BlobEvent;
    if (active) active.ondataavailable?.call(active, oversized);
    expect(active?.state).toBe("inactive");
    await service.finish();
    expect(texts).toEqual(["Long dictation"]);
    service.dispose();
  });

  test("a recording keeps the settings it started with", async () => {
    const sent: string[] = [];
    let settings: TranscriptionSettings = { model: "elevenLabsScribeV2", language: "english" };
    const service = dictation(
      {
        fetch: async (input, init) => {
          const body = init?.body;
          if (!(body instanceof FormData)) throw new Error("Expected a multipart request");
          sent.push(`${String(input)} ${body.get("language_code")}`);
          return new Response(JSON.stringify({ text: "Hello" }));
        },
      },
      undefined,
      () => settings,
    );
    await service.start();
    settings = { model: "azureMAITranscribe2", language: "swedish" };
    await service.finish();
    expect(sent).toEqual(["/api/hosts/host-1/speech/elevenlabs/v1/speech-to-text en"]);
    service.dispose();
  });

  test("PCM speech playback interprets signed little endian samples", () => {
    const samples = new Float32Array(4);
    const context = { createBuffer: () => ({ getChannelData: () => samples }) } as unknown as AudioContext;
    decodePCM16(new Uint8Array([0, 128, 0, 0, 0, 64, 255, 127]), 24000, context);
    expect([...samples]).toEqual([-1, 0, 0.5, 32767 / 32768]);
    expect(() => decodePCM16(new Uint8Array([1]), 24000, context)).toThrow("incomplete PCM");
  });
});

describe("dictation transcription follows the native batch engines", () => {
  type Sent = { url: string; init?: RequestInit };
  function relay(responses: unknown[]) {
    const sent: Sent[] = [];
    const fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
      sent.push({ url: String(input), init });
      return new Response(JSON.stringify(responses.shift()));
    };
    return { sent, fetch };
  }
  function formOf(request?: Sent) {
    const body = request?.init?.body;
    if (!(body instanceof FormData)) throw new Error("Expected a multipart request");
    return body;
  }
  const audio = new Blob(["recorded microphone audio"], { type: "audio/webm" });
  const signal = new AbortController().signal;

  test("Azure MAI-Transcribe-2.5 receives native's clean, unmasked definition and 16 kHz PCM WAV", async () => {
    const { sent, fetch } = relay([{ combinedPhrases: [{ text: "Hej" }, { text: "and hello" }] }]);
    const text = await transcribeRecording(
      "host-1",
      audio,
      { model: "azureMAITranscribe2", language: "englishAndSwedish" },
      signal,
      {
        fetch,
        decode: async (_, rate) => (rate === 16_000 ? new Float32Array([0, 1, -1]) : new Float32Array()),
      },
    );
    expect(text).toBe("Hej\nand hello");
    expect(sent[0]?.url).toBe(
      "/api/hosts/host-1/speech/azure/speechtotext/transcriptions:transcribe?api-version=2025-10-15",
    );
    const form = formOf(sent[0]);
    expect([...form.keys()]).toEqual(["definition", "audio"]);
    expect(JSON.parse(String(form.get("definition")))).toEqual({
      enhancedMode: {
        enabled: true,
        model: "MAI-Transcribe-2.5",
        modelOptions: { transcribeStyle: "clean" },
      },
      profanityFilterMode: "None",
    });
    const wav = new DataView(await (form.get("audio") as File).arrayBuffer());
    expect(wav.byteLength).toBe(50);
    expect(wav.getUint32(24, true)).toBe(16_000);
    expect([wav.getInt16(44, true), wav.getInt16(46, true), wav.getInt16(48, true)]).toEqual([
      0, 32767, -32768,
    ]);
  });

  test("a single language becomes the provider's language and streaming models use their batch model", async () => {
    const azure = relay([{ combinedPhrases: [{ text: "Hej" }] }]);
    await transcribeRecording(
      "host-1",
      audio,
      { model: "azureMAITranscribe2", language: "swedish" },
      signal,
      {
        fetch: azure.fetch,
        decode: async () => new Float32Array([0]),
      },
    );
    expect(JSON.parse(String(formOf(azure.sent[0]).get("definition"))).locales).toEqual(["sv"]);
    const eleven = relay([{ text: "Hello" }]);
    await transcribeRecording(
      "host-1",
      audio,
      { model: "elevenLabsScribeV2Realtime", language: "english" },
      signal,
      { fetch: eleven.fetch },
    );
    const form = formOf(eleven.sent[0]);
    expect(eleven.sent[0]?.url).toBe("/api/hosts/host-1/speech/elevenlabs/v1/speech-to-text");
    expect([...form.keys()]).toEqual(["file", "model_id", "language_code"]);
    expect([form.get("model_id"), form.get("language_code")]).toEqual(["scribe_v2", "en"]);
  });

  test("AssemblyAI uploads, submits language detection for several languages and polls to completion", async () => {
    const { sent, fetch } = relay([
      { upload_url: "https://cdn.assemblyai.com/upload/1" },
      { id: "transcript-1" },
      { status: "processing" },
      { status: "completed", text: "Klart" },
    ]);
    const pauses: number[] = [];
    const text = await transcribeRecording(
      "host-1",
      audio,
      { model: "assemblyAIUniversal35Pro", language: "englishAndSwedish" },
      signal,
      { fetch, wait: async (milliseconds) => void pauses.push(milliseconds) },
    );
    expect(text).toBe("Klart");
    expect(sent.map((request) => request.url.replace("/api/hosts/host-1/speech/assemblyai/", ""))).toEqual([
      "v2/upload",
      "v2/transcript",
      "v2/transcript/transcript-1",
      "v2/transcript/transcript-1",
    ]);
    expect(JSON.parse(String(sent[1]?.init?.body))).toEqual({
      audio_url: "https://cdn.assemblyai.com/upload/1",
      speech_models: ["universal-3-5-pro", "universal-2"],
      language_detection: true,
      language_detection_options: { expected_languages: ["en", "sv"] },
    });
    expect(pauses).toEqual([1000]);
  });

  test("an unreadable AssemblyAI status fails instead of polling forever", async () => {
    const { fetch } = relay([
      { upload_url: "https://cdn.assemblyai.com/upload/1" },
      { id: "transcript-1" },
      {},
    ]);
    await expect(
      transcribeRecording(
        "host-1",
        audio,
        { model: "assemblyAIUniversal35Pro", language: "automatic" },
        signal,
        { fetch, wait: async () => undefined },
      ),
    ).rejects.toThrow("AssemblyAI returned an unreadable transcript status");
  });

  test("an empty transcript is a failure rather than an empty insertion", async () => {
    const { fetch } = relay([{ text: "  " }]);
    await expect(transcribeRecording("host-1", audio, scribe(), signal, { fetch })).rejects.toThrow(
      "Transcription returned no text.",
    );
  });
});
