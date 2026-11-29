import Foundation
import Observation

@Observable @MainActor
final class VisualViewerModel {
    struct Presented: Equatable, Identifiable {
        let visual: VisualID
        let source: String?
        var pinnedVersion: VisualVersion?
        var pointing = false
        var id: VisualID { visual }

        func selection(in catalog: VisualCatalog) -> (visual: Visual, version: VisualVersion)? {
            guard let visual = catalog.visual(titled: self.visual.title) else { return nil }
            return (visual, pinnedVersion ?? visual.latest)
        }
    }

    private(set) var presented: Presented?
    @ObservationIgnored var onOpenChange: (() -> Void)?

    func open(_ row: VisualRow, visual: VisualID, source: String?) {
        presented = Presented(visual: visual, source: source,
                              pinnedVersion: row.placement == .earlier ? row.version : nil)
        onOpenChange?()
    }

    func close() {
        guard presented != nil else { return }
        presented = nil
        onOpenChange?()
    }
    func show(version: VisualVersion?) { presented?.pinnedVersion = version }
    func setPointing(_ pointing: Bool) { presented?.pointing = pointing }

    func resolve(in catalog: VisualCatalog) -> (visual: Visual, version: VisualVersion)? {
        presented?.selection(in: catalog)
    }
}
