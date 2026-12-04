import SwiftUI

struct ConversationProviderMark: View {
    static let symbol = "point.3.connected.trianglepath.dotted"
    let route: String

    var body: some View {
        Image(systemName: Self.symbol)
            .accessibilityLabel("\(route) inference override")
    }
}

struct ConversationProviderPicker: View {
    let address: ConversationAddress
    let directory: RouterAccountDirectory
    let save: (String?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let snapshot = directory.conversationProviders[address.hostID] {
                    let selected = snapshot.selection(for: address.threadID)
                    let isGemini = AgentProvider.provider(forThreadID: address.threadID) == .antigravity
                    choice(isGemini ? "Auto" : "Use Default",
                           route: nil, selected: selected)
                    ForEach(snapshot.options(for: address.threadID)) { route in
                        choice(route.name, route: route.id, selected: selected, details: route.details(showsGeminiUsage: isGemini && route.id == "subscription"))
                    }
                    if case .select(let route)? = selected, !snapshot.options(for: address.threadID).contains(where: { $0.id == route }) {
                        Label("\(route) (unavailable)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    if let unavailable = snapshot.error { Text(unavailable).foregroundStyle(.secondary) }
                } else {
                    Text("Provider choices are unavailable.")
                        .foregroundStyle(.secondary)
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Inference Provider")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
            }
            #if os(macOS)
            .frame(minWidth: 320, minHeight: 250)
            #endif
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func choice(_ title: String, route: String?, selected: ConversationSettingsUpdate.RouteChange?, details: [String] = []) -> some View {
        let isSelected = selected == ConversationSettingsUpdate.RouteChange(route)
        return Button {
            guard !isSelected else { dismiss(); return }
            isSaving = true
            error = nil
            Task { @MainActor in
                defer { isSaving = false }
                do {
                    try await save(route)
                    dismiss()
                } catch is CancellationError {
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    ForEach(details, id: \.self) {
                        Text($0).scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(isSaving)
    }
}
