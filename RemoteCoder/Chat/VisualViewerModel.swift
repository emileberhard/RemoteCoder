import Foundation
import Observation

@Observable @MainActor
final class VisualViewerModel {
    struct Presented: Equatable, Identifiable {
        let visual: VisualID
        let source: String?
        var pinnedVersion: VisualVersion?
        var heldVersion: VisualVersion?
        var pointing = false
        var id: VisualID { visual }

        func selection(in catalog: VisualCatalog) -> (visual: Visual, version: VisualVersion)? {
            guard let visual = catalog.visual(titled: self.visual.title) else { return nil }
            return (visual, pinnedVersion ?? heldVersion ?? visual.latest)
        }
    }

    private(set) var presented: Presented?

    func open(_ row: VisualRow, visual: VisualID, source: String?) {
        presented = Presented(visual: visual, source: source,
                              pinnedVersion: row.placement == .earlier ? row.version : nil)
    }

    func close() { presented = nil }
    func show(version: VisualVersion?) {
        presented?.pinnedVersion = version
        presented?.heldVersion = nil
    }

    func hold(_ version: VisualVersion?, of visual: VisualID) {
        guard presented?.visual == visual else { return }
        presented?.heldVersion = version
    }
    func setPointing(_ pointing: Bool) { presented?.pointing = pointing }

    func resolve(in catalog: VisualCatalog) -> (visual: Visual, version: VisualVersion)? {
        presented?.selection(in: catalog)
    }
}
