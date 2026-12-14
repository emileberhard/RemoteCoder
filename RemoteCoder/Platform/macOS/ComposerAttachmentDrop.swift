#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

extension View {
    func composerAttachmentDrop(screen: ChatScreenModel) -> some View {
        modifier(ComposerAttachmentDropModifier(screen: screen))
    }
}

private struct ComposerAttachmentDropModifier: ViewModifier {
    let screen: ChatScreenModel
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .environment(\.isAttachmentDropTargeted, isTargeted)
            .onDrop(of: [.fileURL, .image], isTargeted: $isTargeted, perform: drop)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard screen.acceptsAttachments, let draft = screen.currentDraft else { return false }
        let files = providers.compactMap { provider -> DeferredImportFile? in
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                return .providedURL(provider)
            }
            return AgentImageFiles.preferredType(among: provider.registeredContentTypes).map { type in
                .providedFile(provider, type: type)
            }
        }
        guard !files.isEmpty else { return false }
        screen.importFiles(files, for: draft)
        return true
    }
}
#endif
