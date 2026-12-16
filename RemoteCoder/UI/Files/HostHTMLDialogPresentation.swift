import SwiftUI

struct HostHTMLDialogPresentation: ViewModifier {
    @Bindable var dialogs: HostHTMLDialogs
    let title: String?

    private var alertTitle: Text {
        if case .visualMicrophone = dialogs.request?.kind {
            return Text("Allow all interactive visuals to use the microphone on this device?")
        }
        return Text(title ?? dialogs.request?.message ?? "")
    }

    func body(content: Content) -> some View {
        content
            .alert(alertTitle, isPresented: $dialogs.showsAlert, presenting: dialogs.request) { request in
                if case .visualMicrophone = request.kind {
                    Button("Don’t Allow", role: .cancel) { dialogs.answerVisualMicrophone(request.id, allow: false) }
                    Button("Allow") { dialogs.answerVisualMicrophone(request.id, allow: true) }
                } else {
                    if dialogs.isTextPrompt { TextField("Response", text: $dialogs.text) }
                    if dialogs.hasCancelButton { Button("Cancel", role: .cancel) { dialogs.cancel() } }
                    Button("OK") { dialogs.accept() }
                }
            } message: { request in
                if case .visualMicrophone = request.kind {
                    Text("Any visual can start recording and send audio over the network as soon as it appears, without asking again. Change this in Settings.")
                } else if title != nil { Text(request.message) }
            }
            .fileImporter(isPresented: $dialogs.showsFileImporter, allowedContentTypes: dialogs.fileTypes,
                allowsMultipleSelection: dialogs.allowsMultipleSelection,
                onCompletion: dialogs.selectedFiles, onCancellation: dialogs.cancel)
    }
}
