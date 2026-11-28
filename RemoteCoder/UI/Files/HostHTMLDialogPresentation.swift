import SwiftUI

struct HostHTMLDialogPresentation: ViewModifier {
    @Bindable var dialogs: HostHTMLDialogs
    let title: String?

    func body(content: Content) -> some View {
        content
            .alert(title ?? dialogs.request?.message ?? "", isPresented: $dialogs.showsAlert) {
                if dialogs.isTextPrompt { TextField("Response", text: $dialogs.text) }
                if dialogs.hasCancelButton { Button("Cancel", role: .cancel) { dialogs.cancel() } }
                Button("OK") { dialogs.accept() }
            } message: {
                if title != nil { Text(dialogs.request?.message ?? "") }
            }
            .fileImporter(isPresented: $dialogs.showsFileImporter, allowedContentTypes: dialogs.fileTypes,
                allowsMultipleSelection: dialogs.allowsMultipleSelection,
                onCompletion: dialogs.selectedFiles, onCancellation: dialogs.cancel)
    }
}
