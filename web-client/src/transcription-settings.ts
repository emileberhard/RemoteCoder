export const transcriptionModels = [
  "elevenLabsScribeV2Realtime",
  "elevenLabsScribeV2",
  "assemblyAIUniversal35ProRealtime",
  "assemblyAIUniversal35Pro",
  "azureMAITranscribe2",
] as const;
export type TranscriptionModel = (typeof transcriptionModels)[number];
export const defaultTranscriptionModel: TranscriptionModel = "elevenLabsScribeV2Realtime";

export const languageHints = {
  automatic: [],
  english: ["en"],
  swedish: ["sv"],
  englishAndSwedish: ["en", "sv"],
} as const satisfies Record<string, readonly string[]>;
export type TranscriptionLanguage = keyof typeof languageHints;
export const transcriptionLanguages = Object.keys(languageHints) as TranscriptionLanguage[];

export type TranscriptionSettings = { model: TranscriptionModel; language: TranscriptionLanguage };

export const transcriptionProviders = [
  { name: "ElevenLabs", models: ["elevenLabsScribeV2Realtime", "elevenLabsScribeV2"] },
  { name: "AssemblyAI", models: ["assemblyAIUniversal35Pro", "assemblyAIUniversal35ProRealtime"] },
  { name: "Azure Speech", models: ["azureMAITranscribe2"] },
] as const satisfies readonly { name: string; models: readonly TranscriptionModel[] }[];
export const transcriptionModelNames: Record<TranscriptionModel, string> = {
  elevenLabsScribeV2Realtime: "Scribe v2 Realtime",
  elevenLabsScribeV2: "Scribe v2",
  assemblyAIUniversal35Pro: "Universal-3.5 Pro",
  assemblyAIUniversal35ProRealtime: "Universal-3.5 Pro Realtime",
  azureMAITranscribe2: "MAI-Transcribe-2.5",
};
export const streamingTranscriptionModels: ReadonlySet<TranscriptionModel> = new Set([
  "elevenLabsScribeV2Realtime",
  "assemblyAIUniversal35ProRealtime",
]);
export const transcriptionLanguageNames: Record<TranscriptionLanguage, string> = {
  automatic: "Automatic",
  english: "English",
  swedish: "Swedish",
  englishAndSwedish: "English & Swedish",
};
