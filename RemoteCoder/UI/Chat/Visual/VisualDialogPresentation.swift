import SwiftUI
import UniformTypeIdentifiers

struct VisualDialogPresentation: ViewModifier {
    @Bindable var dialogs: HTMLVisualDialogs

    func body(content: Content) -> some View {
        let request = dialogs.request
        let isFiles = if case .files = request?.kind { true } else { false }
        let isDialog = request != nil && !isFiles
        let multiple: Bool
        let types: [UTType]
        if case .files(let allowsMultiple, let directories) = request?.kind {
            multiple = allowsMultiple
            types = [directories ? .folder : .item]
        } else {
            multiple = false
            types = [.item]
        }
        content
            .alert(request?.message ?? "", isPresented: Binding(get: { isDialog }, set: { if !$0 { dialogs.cancel() } })) {
                if case .prompt = request?.kind { TextField("Response", text: $dialogs.response) }
                if isDialog, case .alert? = request?.kind {
                    Button("OK") { dialogs.accept() }
                } else {
                    Button("Cancel", role: .cancel) { dialogs.cancel() }
                    Button("OK") { dialogs.accept() }
                }
            }
            .fileImporter(isPresented: Binding(get: { isFiles }, set: { _ in }),
                allowedContentTypes: types, allowsMultipleSelection: multiple) { result in
                switch result {
                case .success(let urls): dialogs.choose(urls)
                case .failure: dialogs.cancel()
                }
            } onCancellation: {
                dialogs.cancel()
            }
    }
}
