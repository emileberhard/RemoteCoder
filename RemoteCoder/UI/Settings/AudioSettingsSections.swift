import DictationLibrary
import SwiftUI

struct TranscriptionSettingsSection: View {
    let workspace: ChatWorkspaceModel
    private var settings: TranscriptionSettingsStore { workspace.transcriptionSettings }
    private var library: SharedDictationLibrary? { workspace.dictationLibrary }
    private var voices: DictationVoiceProfiles { workspace.dictationVoices }
    private var hostID: UUID? { workspace.selectedScreen?.hostID }
    @AppStorage(TranscriptionSettings.sendAudioKey) private var sendAudio = false
    @State private var confirmsVoiceForget = false

    var body: some View {
        @Bindable var settings = workspace.transcriptionSettings
        Section {
            #if os(macOS)
            @Bindable var browserDictation = workspace.browserDictationRole
            Toggle("Browser dictation", isOn: $browserDictation.enabled)
            #endif
            Picker("Provider", selection: providerSelection.nativeSelectionFeedback()) {
                ForEach(TranscriptionProvider.allCases) { provider in
                    Text(provider.name).tag(provider)
                }
            }
            .drillDownPickerStyle()
            .disabled(library?.isSavingSettings == true)

            Picker("Model", selection: modelSelection.nativeSelectionFeedback()) {
                ForEach(selectedModel.provider.models) { model in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.name)
                        Text(captureDescription(model.capture))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(model)
                }
            }
            .drillDownPickerStyle()
            .disabled(library?.isSavingSettings == true)

            if let library, let profile = library.profile {
                Picker("Language", selection: Binding(
                    get: { profile.languages },
                    set: { value in library.setLanguages(value) }
                ).nativeSelectionFeedback()) {
                    ForEach(TranscriptionLanguage.allCases) { language in
                        Text(language.name).tag(language.hints)
                    }
                    if !TranscriptionLanguage.allCases.contains(where: { $0.hints == profile.languages }) {
                        Text(profile.languages.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }.joined(separator: ", "))
                            .tag(profile.languages)
                    }
                }
                .drillDownPickerStyle()
                .disabled(library.isSavingSettings)
            } else {
                Picker("Language", selection: $settings.language.nativeSelectionFeedback()) {
                    ForEach(TranscriptionLanguage.allCases) { language in
                        Text(language.name).tag(language)
                    }
                }
                .drillDownPickerStyle()
            }
            Picker("Voices", selection: Binding(
                get: { workspace.dictationVoiceSelection },
                set: { settings.setVoices($0) }
            ).nativeSelectionFeedback()) {
                ForEach(DictationVoiceSelection.allCases) { selection in Text(selection.title).tag(selection) }
            }
            .drillDownPickerStyle()
            if workspace.dictationVoiceSelection == .onlyMine {
                LabeledContent("My Voice", value: voices.status(for: hostID).rawValue)
                if selectedModel != DictationVoicePolicy.labelledModel {
                    Text("When another voice is heard, audio is also sent to \(DictationVoicePolicy.labelledModel.provider.name) through your gateway. Filtered text comes from \(DictationVoicePolicy.labelledModel.provider.name).")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if workspace.dictationVoiceSelection == .onlyMine || voices.hasProfile {
                Button("Forget My Voice", role: .destructive) { confirmsVoiceForget = true }
                    .confirmationDialog("Forget My Voice?", isPresented: $confirmsVoiceForget) {
                        Button("Forget My Voice", role: .destructive) { Task { await voices.forget() } }
                    } message: {
                        Text("Your voice is forgotten on all your devices and learned again from new dictations. Saved recordings are not deleted.")
                    }
            }

            if let library, let profile = library.profile {
                Toggle("Sync Dictations Between Apps", isOn: Binding(
                    get: { profile.archiveEnabled },
                    set: { library.setArchiveEnabled($0) }
                ))
                .disabled(library.isSavingSettings)
            }
        } header: {
            Text("Dictation")
        }
        .task(id: HistoryInputs(voices: workspace.dictationVoiceSelection, usesLibrary: library?.profile != nil)) {
            workspace.refreshDictationVoices()
        }

        Section {
            Toggle("Send Dictations as Audio", isOn: $sendAudio)
        } header: {
            Text("Experimental")
        } footer: {
            Text("Supported models receive the full recording, including background voices. As recordings build up in a chat, replies can become much slower.")
        }
    }

    private struct HistoryInputs: Equatable {
        let voices: DictationVoiceSelection
        let usesLibrary: Bool
    }

    private var selectedModel: TranscriptionModel {
        library?.model(fallback: settings.model) ?? settings.model
    }

    private var modelSelection: Binding<TranscriptionModel> {
        Binding(get: { selectedModel }, set: { value in
            if let library, library.profile != nil { library.setModel(value) }
            else { settings.model = value }
        })
    }

    private var providerSelection: Binding<TranscriptionProvider> {
        Binding(get: { selectedModel.provider }, set: { value in
            guard value != selectedModel.provider, let model = value.models.first else { return }
            modelSelection.wrappedValue = model
        })
    }

    private func captureDescription(_ capture: TranscriptionCapture) -> String {
        switch capture {
        case .streaming: "Transcribes while you speak"
        case .batch: "Transcribes after you stop"
        }
    }
}
