import DictationLibrary
import Foundation
import Testing
@testable import RemoteCoder
import SpeechKit

struct TranscriptionSettingsTests {
    @Test func removedProviderSelectionsUseTheAvailableDefault() {
        let defaults = InMemoryDefaults()
        for selection in ["openAIGPT4oMini", "gemini35Flash"] {
            defaults.set(selection, forKey: "transcription.model")
            #expect(TranscriptionSettings.model(defaults: defaults) == .elevenLabsScribeV2Realtime)
        }
        #expect(TranscriptionModel(rawValue: "elevenLabsScribeV2Realtime") == .elevenLabsScribeV2Realtime)
        #expect(TranscriptionModel.azureMAITranscribe2.capture == .batch)
    }

    @Test(arguments: ["azure/MAI-Transcribe-2/progressive", "azure/MAI-Transcribe-2/batch"])
    func savedAzurePlansRetainTheirModelAndOptions(modelID: String) throws {
        let profile = DictationProfile(archiveEnabled: true, preferredModel: modelID,
            languages: ["sv"], dictionary: ["Mumla"], cleanupEnabled: false,
            outputLanguage: nil, thinkingLevel: "minimal")
        let capabilities = try DictationCapabilities(models: [modelID], fallbackModel: modelID,
            supportsCleanup: false, modelOptions: [modelID: ["transcribeStyle": "clean"]])
        let plan = DictationPlan(unverifiedProfile: profile, context: .chat, capabilities: capabilities)
        let configuration = try TranscriptionConfiguration(plan: plan,
            local: TranscriptionConfiguration(model: .elevenLabsScribeV2, language: .automatic))
        #expect(configuration.model == .azureMAITranscribe2)
        #expect(configuration.languageHints == ["sv"])
        #expect(configuration.customVocabulary == ["Mumla"])
        #expect(plan.effectiveModel == modelID)
    }

    @Test @MainActor func choosingAProviderMovesTheModelIntoIt() {
        let store = TranscriptionSettingsStore(defaults: InMemoryDefaults())
        store.model = .elevenLabsScribeV2
        #expect(store.provider == .elevenLabs)

        store.provider = .assemblyAI
        #expect(store.model == TranscriptionProvider.assemblyAI.models.first)

        // Re-selecting the current provider keeps the chosen model.
        store.model = .assemblyAIUniversal35ProRealtime
        store.provider = .assemblyAI
        #expect(store.model == .assemblyAIUniversal35ProRealtime)
    }
}

struct RealtimeTranscriptionTests {
    @Test(arguments: TranscriptionModel.allCases)
    func onlyStreamingModelsBuildASessionAtTheirProviderSampleRate(model: TranscriptionModel) async throws {
        let configuration = TranscriptionConfiguration(model: model, language: .english)
        switch model.capture {
        case .streaming:
            #expect(try await RealtimeTranscription.make(configuration: configuration, access: .fixture).session.sampleRate == 16_000)
        case .batch:
            await #expect(throws: RealtimeTranscriptionError.self) {
                try await RealtimeTranscription.make(configuration: configuration, access: .fixture)
            }
        }
    }
}
