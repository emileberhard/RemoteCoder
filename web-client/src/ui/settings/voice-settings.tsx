import { useEffect, useState } from "react";
import { effectiveVoice, listVoices, voiceTitle } from "../../platform/voice";
import {
  defaultTranscriptionModel,
  streamingTranscriptionModels,
  type TranscriptionLanguage,
  type TranscriptionModel,
  transcriptionLanguageNames,
  transcriptionLanguages,
  transcriptionModelNames,
  transcriptionProviders,
} from "../../transcription-settings";
import { failure } from "../../workspace/load-state";
import { useWorkspace } from "../workspace-context";

type Catalog = Readonly<
  { status: "loading" } | { status: "ready"; voices: string[] } | { status: "failed"; error: string }
>;

export function VoiceSettings() {
  const workspace = useWorkspace();
  const model = workspace.preference("transcription.model") ?? defaultTranscriptionModel;
  const language = workspace.preference("transcription.language") ?? "automatic";
  const provider = transcriptionProviders.find((entry) =>
    (entry.models as readonly TranscriptionModel[]).includes(model),
  );
  const [catalog, setCatalog] = useState<Catalog>({ status: "loading" });
  const hostId = workspace.selectedHost?.target.hostId;
  useEffect(() => {
    if (!hostId) return setCatalog({ status: "failed", error: "Choose a configured host first" });
    let current = true;
    setCatalog({ status: "loading" });
    listVoices(workspace.featureTransport())
      .then((voices) => current && setCatalog({ status: "ready", voices }))
      .catch((error) => current && setCatalog({ status: "failed", error: failure(error) }));
    return () => {
      current = false;
    };
  }, [workspace, hostId]);
  const voices = catalog.status === "ready" ? catalog.voices : [];
  return (
    <>
      <section className="settings-section">
        <h3>Dictation</h3>
        <label className="account-route">
          <span>Provider</span>
          <select
            className="settings-select"
            value={provider?.name}
            onChange={(event) => {
              const next = transcriptionProviders.find((entry) => entry.name === event.target.value);
              if (next && next !== provider) workspace.setPreference("transcription.model", next.models[0]);
            }}
          >
            {transcriptionProviders.map((entry) => (
              <option key={entry.name} value={entry.name}>
                {entry.name}
              </option>
            ))}
          </select>
        </label>
        <label className="account-route">
          <span>Model</span>
          <select
            className="settings-select"
            value={model}
            onChange={(event) =>
              workspace.setPreference("transcription.model", event.target.value as TranscriptionModel)
            }
          >
            {(provider?.models ?? []).map((entry) => (
              <option key={entry} value={entry}>
                {transcriptionModelNames[entry]} ·{" "}
                {streamingTranscriptionModels.has(entry)
                  ? "Transcribes while you speak"
                  : "Transcribes after you stop"}
              </option>
            ))}
          </select>
        </label>
        <label className="account-route">
          <span>Language</span>
          <select
            className="settings-select"
            value={language}
            onChange={(event) =>
              workspace.setPreference("transcription.language", event.target.value as TranscriptionLanguage)
            }
          >
            {transcriptionLanguages.map((entry) => (
              <option key={entry} value={entry}>
                {transcriptionLanguageNames[entry]}
              </option>
            ))}
          </select>
        </label>
      </section>
      <section className="settings-section">
        <h3>Experimental</h3>
        <label className="switch-row">
          <span>Send Dictations as Audio</span>
          <input
            type="checkbox"
            role="switch"
            className="switch"
            checked={workspace.sendsDictationAudio}
            aria-checked={workspace.sendsDictationAudio}
            aria-describedby="dictation-audio-warning"
            onChange={(event) => workspace.setPreference("transcription.sendAudio", event.target.checked)}
          />
        </label>
        <small className="subtle" id="dictation-audio-warning">
          Supported models receive the full recording, including background voices. As recordings build up in
          a chat, replies can become much slower.
        </small>
      </section>
      <section className="settings-section">
        <h3>Voice Mode</h3>
        <label className="account-route">
          <span>Voice</span>
          <select
            className="settings-select"
            value={effectiveVoice(workspace.preference("realtimeVoice.selectedVoice"), voices)}
            disabled={!voices.length}
            onChange={(event) => workspace.setPreference("realtimeVoice.selectedVoice", event.target.value)}
          >
            {voices.map((voice) => (
              <option key={voice} value={voice}>
                {voiceTitle(voice)}
              </option>
            ))}
          </select>
        </label>
        {catalog.status === "loading" && <small className="subtle">Loading voices…</small>}
        {catalog.status === "failed" && <p className="error">{catalog.error}</p>}
      </section>
    </>
  );
}
