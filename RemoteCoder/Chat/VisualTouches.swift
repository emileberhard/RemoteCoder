import Foundation

@MainActor
final class VisualTouches {
    private struct Touch {
        var version: VisualVersion
        var saved = false
        var errors: [String] = []
    }

    private var touches: [ConversationAddress: [VisualID: Touch]] = [:]
    private var recent: [ConversationAddress] = []
    private var order: [ConversationAddress: [VisualID]] = [:]
    static let maximumConversations = 16

    private func record(_ id: VisualID, version: VisualVersion, change: (inout Touch) -> Void) {
        let address = id.conversation
        var touch = touches[address]?[id] ?? Touch(version: version)
        touch.version = version
        change(&touch)
        touches[address, default: [:]][id] = touch
        recent.removeAll { $0 == address }
        recent.append(address)
        order[address, default: []].removeAll { $0 == id }
        order[address, default: []].append(id)
        if let ids = order[address], ids.count > VisualStateStore.maximumVisuals {
            touches[address]?[ids[0]] = nil
            order[address]?.removeFirst()
        }
        if recent.count > Self.maximumConversations, let oldest = recent.first { clear(oldest) }
    }

    func recordSave(_ visual: VisualID, version: VisualVersion) {
        record(visual, version: version) { $0.saved = true }
    }

    func recordError(_ message: String, on visual: VisualID, version: VisualVersion) {
        record(visual, version: version) {
            guard !$0.errors.contains(message) else { return }
            $0.errors = Array(($0.errors + [message]).suffix(VisualContext.maximumErrors))
        }
    }

    func contexts(for conversation: ConversationAddress, open: (VisualID, VisualVersion)?,
                  sent: (VisualID, VisualVersion)?, fixing: (VisualID, VisualVersion)?,
                  pins: [VisualPin], catalog: VisualCatalog) -> [(VisualID, VisualContext)] {
        let candidates = (order[conversation] ?? []).filter { touches[conversation]?[$0]?.saved == true }
            + pins.map { VisualID(conversation: conversation, title: $0.title) }
            + [open?.0, sent?.0, fixing?.0].compactMap { $0 }
        var seen: Set<VisualID> = []
        return Array(candidates.reversed().filter { seen.insert($0).inserted }
            .prefix(VisualContext.maximumPerMessage)).reversed().compactMap { id in
            let touch = touches[conversation]?[id]
            let matchingPins = pins.filter { $0.title.utf8.elementsEqual(id.title.utf8) }
            let version = matchingPins.first?.version
                ?? [fixing, sent, open].compactMap { $0 }.first { $0.0 == id }?.1.reference.digest
                ?? touch?.version.reference.digest
                ?? catalog.visual(titled: id.title)?.latest.reference.digest
            guard let version else { return nil }
            return (id, VisualContext(title: id.title, version: version, open: open?.0 == id, sent: sent?.0 == id,
                pins: matchingPins.prefix(VisualContext.maximumPins).enumerated().map {
                    .init(n: $0.offset + 1, label: $0.element.label, selector: $0.element.selector)
                }, errors: touch?.errors ?? [], state: nil))
        }
    }

    func clear(_ conversation: ConversationAddress) {
        touches[conversation] = nil
        order[conversation] = nil
        recent.removeAll { $0 == conversation }
    }
}
