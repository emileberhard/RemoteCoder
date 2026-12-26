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
        var file: TurnEdits.File.ID
    }

    var model: ChangeReviewModel?
    var request: TurnReviewRequest?
    var file: OpenFile?

    func show(_ id: TurnEdits.File.ID?) {
        file = id.flatMap { id in file.map { OpenFile(footprint: $0.footprint, file: id) } }
    }
}

extension EnvironmentValues {
    @Entry var reviewPresentation: ReviewPresentation?
}
