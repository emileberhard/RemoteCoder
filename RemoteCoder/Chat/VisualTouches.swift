import Foundation

@MainActor
final class VisualTouches {
    typealias Registration = Task<VisualStateStore.SaveReceipt, any Error>

    struct Batch {
        let contexts: [VisualContext]
        fileprivate var carried: [VisualID: UUID]

        init(contexts: [VisualContext], carried: [VisualID: UUID] = [:]) {
            self.contexts = contexts
            self.carried = carried
        }
    }

    struct Capture {
        let address: ConversationAddress
        fileprivate let touches: [VisualID: Touch]
        fileprivate let ordered: [VisualID]

        var registrations: [Registration] { touches.values.compactMap(\.registration) }
    }

    fileprivate struct Touch {
        var id = UUID()
        var version: VisualVersion
        var registration: Registration?
        var errors: [String] = []
    }

    private var touches: [ConversationAddress: [VisualID: Touch]] = [:]
    private var recent: [ConversationAddress] = []
    private var order: [ConversationAddress: [VisualID]] = [:]
    static let maximumConversations = 16

    private func record(_ id: VisualID, version: VisualVersion, change: (inout Touch) -> Void) {
        let address = id.conversation
        var touch = touches[address]?[id] ?? Touch(version: version)
        touch.id = UUID()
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

    func recordSave(_ visual: VisualID, version: VisualVersion, registration: Registration) {
        record(visual, version: version) { $0.registration = registration }
    }

    func registration(for visual: VisualID) -> Registration? { touches[visual.conversation]?[visual]?.registration }

    func capture(for address: ConversationAddress) -> Capture {
        Capture(address: address, touches: touches[address] ?? [:], ordered: order[address] ?? [])
    }

    func recordError(_ message: String, on visual: VisualID, version: VisualVersion) {
        let bytes = message.utf8
        var end = bytes.index(bytes.startIndex, offsetBy: min(bytes.count, VisualContext.maximumErrorBytes))
        while end.samePosition(in: message.unicodeScalars) == nil { end = bytes.index(before: end) }
        let safe = String(decoding: bytes[..<end], as: UTF8.self)
        record(visual, version: version) {
            guard !$0.errors.contains(safe), $0.errors.count < VisualContext.maximumErrors else { return }
            $0.errors.append(safe)
        }
    }

    func contexts(for capture: Capture, open: (VisualID, VisualVersion)?,
                  sent: (VisualID, VisualVersion)?, fixing: (VisualID, VisualVersion)?,
                  pins: [VisualPin], catalog: VisualCatalog, known: [VisualID: VisualState]) -> Batch {
        let candidates: [VisualID]
        if let source = sent ?? fixing {
            candidates = [source.0]
        } else {
            candidates = capture.ordered.filter { capture.touches[$0]?.registration != nil }
                + pins.map { VisualID(conversation: capture.address, title: $0.title) }
                + [open?.0].compactMap { $0 }
        }
        var seen: Set<VisualID> = []
        var carried: [VisualID: UUID] = [:]
        let contexts: [VisualContext] = Array(candidates.reversed().filter { seen.insert($0).inserted }
            .prefix(VisualContext.maximumPerMessage)).reversed().compactMap { id in
            let touch = capture.touches[id]
            let matchingPins = pins.filter { $0.title.utf8.elementsEqual(id.title.utf8) }
            let version = matchingPins.first?.version
                ?? [fixing, sent, open].compactMap { $0 }.first { $0.0 == id }?.1.reference.digest
                ?? touch?.version.reference.digest
                ?? catalog.visual(titled: id.title)?.latest.reference.digest
            guard let version else { return nil }
            let state = known[id].flatMap { value in
                value.json == nil ? nil : VisualContext.StatePointer(revision: value.revision, path: value.path)
            }
            if let touch { carried[id] = touch.id }
            return VisualContext(title: id.title, version: version, open: open?.0 == id, sent: sent?.0 == id,
                pins: matchingPins.prefix(VisualContext.maximumPins).enumerated().map {
                    .init(n: $0.offset + 1, label: $0.element.label, selector: $0.element.selector)
                }, errors: touch?.errors ?? [], state: state)
        }
        return Batch(contexts: contexts, carried: carried)
    }

    func accepted(_ batch: Batch) {
        for (visual, stamp) in batch.carried where touches[visual.conversation]?[visual]?.id == stamp {
            let conversation = visual.conversation
            touches[conversation]?[visual] = nil
            order[conversation]?.removeAll { $0 == visual }
            if touches[conversation]?.isEmpty == true { clear(conversation) }
        }
    }

    private func clear(_ conversation: ConversationAddress) {
        touches[conversation] = nil
        order[conversation] = nil
        recent.removeAll { $0 == conversation }
    }
}
