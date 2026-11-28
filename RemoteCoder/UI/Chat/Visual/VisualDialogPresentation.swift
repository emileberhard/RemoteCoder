import SwiftUI

struct VisualDialogPresentation: ViewModifier {
    @Bindable var dialogs: HostHTMLDialogs

    func body(content: Content) -> some View {
        content
            .alert(dialogs.request?.message ?? "", isPresented: $dialogs.showsAlert) {
                if dialogs.isTextPrompt { TextField("Response", text: $dialogs.text) }
                if dialogs.hasCancelButton { Button("Cancel", role: .cancel) { dialogs.cancel() } }
                Button("OK") { dialogs.accept() }
            }
            .fileImporter(isPresented: $dialogs.showsFileImporter, allowedContentTypes: dialogs.fileTypes,
                allowsMultipleSelection: dialogs.allowsMultipleSelection,
                onCompletion: dialogs.selectedFiles, onCancellation: dialogs.cancel)
    }
}
