import Foundation
import Observation

@Observable @MainActor
final class VisualViewerModel {
    struct Presented: Equatable, Identifiable {
        let visual: VisualID
        let sourceFrame: CGRect?
        var pinnedVersion: VisualVersion?
        var pointing = false
        var id: VisualID { visual }
    }

    private(set) var presented: Presented?

    func open(_ row: VisualRow, visual: VisualID, sourceFrame: CGRect?) {
        presented = Presented(visual: visual, sourceFrame: sourceFrame,
                              pinnedVersion: row.placement == .earlier ? row.version : nil)
    }

    func close() { presented = nil }
    func show(version: VisualVersion?) { presented?.pinnedVersion = version }
    func setPointing(_ pointing: Bool) { presented?.pointing = pointing }

    func resolve(in catalog: VisualCatalog) -> (visual: Visual, version: VisualVersion)? {
        guard let presented, let visual = catalog.visual(titled: presented.visual.title) else { return nil }
        return (visual, presented.pinnedVersion ?? visual.latest)
    }
}
