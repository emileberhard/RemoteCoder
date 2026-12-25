import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct TargetModelFixture {
    let temporaryStorage: TemporaryHostStorage
    let target: ChatTargetModel

    init(haptics: HapticService = .shared) {
        let temporary = TemporaryHostStorage()
        temporaryStorage = temporary
        target = ChatTargetModel(host: GatewayHostConfiguration(id: UUID(), name: "Test target", hostname: "127.0.0.1",
            port: 1, authToken: "test", transport: .trustedNetwork), chatDefaults: temporary.defaults,
            modelPickerPreferences: ModelPickerPreferences(defaults: temporary.defaults),
            syncedPreferences: SyncedPreferenceStore(defaults: temporary.defaults, keys: []), haptics: haptics,
            voiceCalls: TestVoiceCalls.center, backgroundExecution: StubBackgroundExecution(), uploadContinuation: ForegroundUploadContinuation(),
            gatewayPolicy: .production, storage: temporary.storage,
            htmlVisuals: HTMLVisualServices(directory: temporary.storage.root.appending(path: "html-visuals")), dictationVoices: temporary.voiceProfiles)
    }

    func cleanUp() async {
        target.hostServices.files.beginRetirement()
        let retired = await target.retire()
        await target.hostServices.files.retire()
        guard retired else { Issue.record("Draft retirement failed; fixture storage is retained for recovery"); return }
        temporaryStorage.cleanUp()
    }
}
