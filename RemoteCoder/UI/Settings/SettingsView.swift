import SwiftUI

struct SettingsPage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .navigationTitle(title)
            .inlineNavigationTitle()
    }
}

struct HostsSettingsPage: View {
    let workspace: ChatWorkspaceModel
    @Environment(HostStore.self) private var hosts

    var body: some View {
        GatewayHostsSettings(settings: hosts, workspace: workspace) { gateways in
            SettingsPage(title: "Hosts") {
                gateways
                Section {
                    NavigationLink("Cluster") { ClusterSettingsView(workspace: workspace) }
                }
            }
        }
    }
}

struct AutomationsSettingsPage: View {
    let workspace: ChatWorkspaceModel
    let isVisible: Bool
    let dismissSettings: DismissAction

    var body: some View {
        AutomationsAuthorityView(workspace: workspace)
            .environment(workspace.automationDrafts)
            .environment(\.automationSurfaceVisible, isVisible)
            .environment(\.automationConversationOpener, { route in
                let address = try await workspace.prepareAutomationConversation(route)
                guard workspace.switchConversation(to: address) != .refusedWhileDictating else { return false }
                dismissSettings()
                return true
            })
    }
}

struct VoiceSettingsPage: View {
    let workspace: ChatWorkspaceModel

    var body: some View {
        #if os(iOS)
        SettingsPage(title: "Voice & Dictation") {
            RealtimeVoiceSettingsSection(workspace: workspace)
            TranscriptionSettingsSection(workspace: workspace)
        }
        #else
        SettingsPage(title: "Dictation") {
            TranscriptionSettingsSection(workspace: workspace)
        }
        #endif
    }
}

struct ModelsInPickersSection: View {
    let workspace: ChatWorkspaceModel

    var body: some View {
        Section("Models in Pickers") {
            GatewayModelsSettingsRow(provider: .codex, catalog: workspace.codexModelCatalog, preferences: workspace.modelPickerPreferences)
            ClaudeModelsSettingsRow(catalog: workspace.codexModelCatalog.source?.service.catalog,
                                    preferences: workspace.modelPickerPreferences)
            GatewayModelsSettingsRow(provider: .antigravity, catalog: workspace.codexModelCatalog,
                                     preferences: workspace.modelPickerPreferences)
        }
    }
}

struct ProviderSettingsLabel: View {
    let provider: AgentProvider
    let value: String
    @InterfaceScaledMetric(relativeTo: .body) private var markSize: CGFloat = 20

    var body: some View {
        LabeledContent {
            Text(value)
        } label: {
            Label {
                Text(provider.settingsTitle)
            } icon: {
                Image(provider.markImage)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(provider.markStyle)
                    .frame(width: markSize, height: markSize)
            }
        }
    }
}

extension AgentProvider {
    var settingsTitle: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .antigravity: "Gemini"
        }
    }

    var messagePrompt: String {
        switch self {
        case .codex: "Message Codex…"
        case .claude: "Message Claude…"
        case .antigravity: "Message Gemini…"
        }
    }
}
