import CoreGraphics
import Foundation

@MainActor
final class TranscriptReadingCapture: TranscriptReadingPositionCapturing {
    enum Mode {
        case latest
        case reading
    }

    private var frames: [String: CGRect] = [:]
    private var viewport = CGRect.zero
    private weak var position: TranscriptReadingPosition?
    private var scope: UUID?
    private var mode: (@MainActor () -> Mode)?

    func attach(_ position: TranscriptReadingPosition, scope: UUID, mode: @escaping @MainActor () -> Mode) {
        if let scope = self.scope { self.position?.detach(self, scope: scope) }
        self.position = position
        self.scope = scope
        self.mode = mode
        position.attach(self, scope: scope)
    }

    func detach() {
        captureReadingPosition()
        if let scope { position?.detach(self, scope: scope) }
        position = nil
        scope = nil
        mode = nil
    }

    func updateViewport(_ viewport: CGRect) {
        self.viewport = viewport
    }
    func setFrame(_ frame: CGRect?, rowID: String) {
        frames[rowID] = frame
    }
    func retainRows(_ ids: Set<String>) { frames = frames.filter { ids.contains($0.key) } }

    func runwayViewportCount(from rowIDs: some Sequence<String>) -> CGFloat? {
        guard viewport.height > 0 else { return nil }
        for rowID in rowIDs {
            if let frame = frames[rowID], frame.height > 0 {
                return (viewport.minY - frame.minY) / viewport.height
            }
        }
        return nil
    }

    func captureReadingPosition() {
        guard let position, let mode else { return }
        switch mode() {
        case .latest:
            position.record(isFollowingLatest: true, anchor: nil)
        case .reading:
            let selection = readingSelection()
            position.record(isFollowingLatest: false, anchor: selection.steady ?? selection.first)
        }
    }

    func readingTarget() -> TranscriptReadingAnchor? { readingSelection().steady }

    private func readingSelection() -> (steady: TranscriptReadingAnchor?, first: TranscriptReadingAnchor?) {
        var steady: TranscriptReadingAnchor?
        var first: (anchor: TranscriptReadingAnchor, minY: CGFloat)?
        for (id, frame) in frames {
            guard let candidate = TranscriptReadingAnchor(rowID: id, frame: frame, viewport: viewport) else { continue }
            if first.map({ (frame.minY, id) < ($0.minY, $0.anchor.rowID) }) ?? true {
                first = (candidate, frame.minY)
            }
            if let alignment = candidate.identityAlignment,
               steady.map({ (abs(alignment), id) < (abs($0.alignment.fraction), $0.rowID) }) ?? true {
                steady = candidate
            }
        }
        return (steady, first?.anchor)
    }
}
