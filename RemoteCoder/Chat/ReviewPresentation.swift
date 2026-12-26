import SwiftUI

struct TurnReviewRequest: Identifiable {
    let id = UUID()
    let hostID: UUID
    let threadID: String?
    let footprint: ChangeFootprint
    let file: TurnEdits.File.ID?
}

@MainActor
@Observable
final class ReviewPresentation {
    struct OpenFile {
        let footprint: ChangeFootprint
        let file: TurnEdits.File.ID
    }

    private(set) var model: ChangeReviewModel?
    private var footprint: ChangeFootprint?
    var request: TurnReviewRequest?
    @ObservationIgnored private var savedDraft: ChangeReviewModel?

    var file: OpenFile? {
        guard let footprint, let id = model?.openedFile else { return nil }
        return OpenFile(footprint: footprint, file: id)
    }

    func visibleReview(for screen: ChatScreenModel) -> ChangeReviewModel? {
        guard let model = current(for: screen), !model.needsRead else { return nil }
        return model
    }

    private func current(for screen: ChatScreenModel) -> ChangeReviewModel? {
        guard let model, screen.canReviewChanges,
              model.reviews(conversation: screen.activeSessionID, through: screen.target.gatewayClient) else { return nil }
        return model
    }

    func follow(_ screen: ChatScreenModel) {
        guard current(for: screen) == nil else { return }
        if let model {
            model.stop()
            if model.writtenNoteCount > 0 { savedDraft = model }
            self.model = nil
            footprint = nil
        }
        if let savedDraft, screen.canReviewChanges,
           savedDraft.reviews(conversation: screen.activeSessionID, through: screen.target.gatewayClient) {
            model = savedDraft
            self.savedDraft = nil
        }
    }

    func open(on screen: ChatScreenModel, turnID: String?, file: OpenFile?) -> Bool {
        guard screen.canReviewChanges, let conversation = screen.activeSessionID else { return false }
        follow(screen)
        let model = self.model ?? ChangeReviewModel(conversation: conversation, client: screen.target.gatewayClient)
        self.model = model
        footprint = file?.footprint
        model.open(turnID: turnID, file: file?.file)
        return true
    }

    func show(_ id: TurnEdits.File.ID?) {
        if let id {
            model?.selectFile(id)
        } else {
            footprint = nil
        }
    }
}

extension EnvironmentValues {
    @Entry var reviewPresentation: ReviewPresentation?
}
