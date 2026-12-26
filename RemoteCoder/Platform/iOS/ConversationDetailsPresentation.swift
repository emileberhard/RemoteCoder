import SwiftUI

struct ConversationDetailsPresentation: ViewModifier {
    let screen: ChatScreenModel
    let reviews: ReviewPresentation
    @Binding var isReviewingChanges: Bool
    let onAddReviewComments: (String) -> Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isReviewingChanges, onDismiss: { reviews.model?.stop() }) {
                if let model = reviews.model {
                    ChangeReviewSheet(reviews: reviews, model: model, remoteHomePath: screen.target.remoteHomePath,
                                      canAddComments: screen.acceptsReviewComments, onAddComments: onAddReviewComments)
                        .chatPresentationDiagnostics("sheet-changes")
                }
            }
    }
}

private struct ChangeReviewSheet: View {
    let reviews: ReviewPresentation
    let model: ChangeReviewModel
    let remoteHomePath: String?
    let canAddComments: Bool
    let onAddComments: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var detent: PresentationDetent

    init(reviews: ReviewPresentation, model: ChangeReviewModel, remoteHomePath: String?, canAddComments: Bool,
         onAddComments: @escaping (String) -> Bool) {
        self.reviews = reviews
        self.model = model
        self.remoteHomePath = remoteHomePath
        self.canAddComments = canAddComments
        self.onAddComments = onAddComments
        _detent = State(initialValue: reviews.file == nil ? .large : .fileReview)
    }

    var body: some View {
        content
            .presentationDetents([.fileReview, .large], selection: $detent)
            .presentationDragIndicator(reviews.file == nil ? .hidden : .visible)
            .presentationContentInteraction(.scrolls)
            .onChange(of: reviews.file == nil) { _, showsAll in
                if showsAll { detent = .large }
            }
            .onChange(of: model.focusedNote) { _, note in
                if note != nil { detent = .large }
            }
    }

    @ViewBuilder private var content: some View {
        if let open = reviews.file {
            ChangedFileView(model: model, footprint: open.footprint, fileID: open.file, show: reviews.show,
                            canAddComments: canAddComments, onAddComments: onAddComments) {
                HapticService.shared.play(.disclosure)
                dismiss()
            }
        } else {
            review
        }
    }

    private var review: some View {
        NavigationStack {
            ChangeReviewView(model: model, remoteHomePath: remoteHomePath, canAddComments: canAddComments,
                             onAddComments: onAddComments)
                .navigationTitle(model.turnID == nil ? "Changes" : "Turn Changes")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") {
                            HapticService.shared.play(.disclosure)
                            dismiss()
                        }
                        .accessibilityIdentifier("change-review-close")
                    }
                }
        }
    }
}

private extension PresentationDetent {
    static let fileReview = PresentationDetent.fraction(0.62)
}
