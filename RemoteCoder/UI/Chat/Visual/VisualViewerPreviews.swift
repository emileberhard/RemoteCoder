#if DEBUG && os(iOS)
import CryptoKit
import SwiftUI

struct PreviewVisualRows: View {
    enum Mode: String {
        case rows = "visualRows"
        case viewer = "visualViewer"

        static var launchState: Self? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let flag = arguments.firstIndex(of: "-visual-object-preview"), arguments.indices.contains(flag + 1) else { return nil }
            return Self(rawValue: arguments[flag + 1])
        }
    }

    let mode: Mode
    @Environment(\.chatScreenPreview) private var context
    @State private var rows: [VisualRow] = []
    @State private var visibility = TranscriptVisibility()

    init(_ mode: Mode) {
        self.mode = mode
    }

    var body: some View {
        if let screen = context?.screen {
            VStack(alignment: .leading, spacing: TranscriptLayout.spacing + 2 * TranscriptLayout.rowInset) {
                ForEach(rows, id: \.rowID) { row in
                    VisualTranscriptRow(row: row)
                        .environment(\.transcriptRowVisibility, TranscriptRowVisibility(rowID: row.rowID, visibility: visibility))
                        .modifier(MessageActionStrip(controls: MessageActionControls(
                            target: MessageActionTarget(message: ChatMessage(role: .codex, text: ""), fragmentIDs: []),
                            visual: row, renderedMessages: screen.target.renderedMessages,
                            actions: MessageActions(fork: { _ in }, edit: nil, count: nil, selectText: nil))))
                }
            }
            .task {
                guard let documents = context?.visualDocuments else { return }
                do { try await seed(screen: screen, documents: documents) } catch {
                    screen.present(.conversation(error.localizedDescription))
                }
            }
        }
    }

    @concurrent
    private static func store(_ data: Data, hostID: UUID, in documents: HTMLVisualDocumentCache) async throws -> HTMLVisualReference {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "rc-visual:" + hash), let reference = HTMLVisualReference(url: url) else {
            throw URLError(.badURL)
        }
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        try data.write(to: path, options: .atomic)
        defer { try? FileManager.default.removeItem(at: path) }
        _ = try await documents.store(hostID: hostID, reference: reference, source: path)
        return reference
    }

    private func seed(screen: ChatScreenModel, documents: HTMLVisualDocumentCache) async throws {
        let title = "Trip plan"
        let html = """
        <!doctype html><meta charset="utf-8"><style>
        body{padding:1rem;background:var(--rc-background);color:var(--rc-text)}
        h1{font-size:1.6em;margin:.2em 0}
        p{color:var(--rc-secondary-text)}
        section{padding:1em;margin:.65em 0;border-radius:.8em;background:var(--rc-surface)}
        input{accent-color:var(--rc-accent)}
        </style>
        <h1>Two days in Copenhagen</h1><p>Weekend in June</p>
        <section data-rc-label="Day 1"><strong>Day 1</strong><p>Train, lunch and the canal walk.</p><label><input type="checkbox" checked> Train booked</label></section>
        <section data-rc-label="Day 2 card"><strong>Day 2</strong><p>Botanical garden and the design museum.</p><label><input type="checkbox"> Pack lunch</label></section>
        <section data-rc-label="Where to eat"><strong>Where to eat</strong><p>Torvehallerne for lunch, a bakery near Nørreport for breakfast and dinner by the harbour.</p></section>
        <section data-rc-label="Getting around"><strong>Getting around</strong><p>City bikes for short hops, the metro to the airport and a harbour bus between the museums.</p></section>
        <section data-rc-label="Packing"><strong>Packing</strong><p>Rain jacket, comfortable shoes, a power bank and the museum tickets.</p><label><input type="checkbox"> Tickets printed</label></section>
        <section data-rc-label="Budget"><strong>Budget</strong><p>Train 900 kr, hotel 2 400 kr, food 1 200 kr and museums 400 kr.</p></section>
        <section data-rc-label="Evenings"><strong>Evenings</strong><p>Tivoli on Saturday night and a jazz bar in Christianshavn on Sunday.</p></section>
        <section data-rc-label="Rainy day"><strong>Rainy day</strong><p>The national gallery, the glass house in the botanical garden and a long lunch.</p></section>
        <section data-rc-label="Souvenirs"><strong>Souvenirs</strong><p>Liquorice from the market, a print from the design museum and coffee beans.</p></section>
        """
        let olderHTML = html.replacingOccurrences(of: "Two days in Copenhagen", with: "Copenhagen weekend")
        let earlierReference = try await Self.store(Data(olderHTML.utf8), hostID: screen.hostID, in: documents)
        let reference = try await Self.store(Data(html.utf8), hostID: screen.hostID, in: documents)
        let earlier = VisualVersion(reference: earlierReference, itemID: "visual-preview-earlier")
        let latest = VisualVersion(reference: reference, itemID: "visual-preview-latest")
        let catalog = VisualCatalog(visuals: [Visual(title: title, earlier: [earlier], latest: latest)], coversNewestHistory: true, coversOldestHistory: true)
        let row = VisualRow(title: title, turnID: nil, version: latest, placement: .latest)
        screen.showVisualPreview(catalog, threadID: "visual-preview")
        rows = [VisualRow(title: title, turnID: nil, version: earlier, placement: .earlier), row]
        visibility.setVisibleRowIDs(Set(rows.map(\.rowID)))
        if mode == .viewer {
            screen.openVisual(row, from: row.rowID)
            screen.viewer.setPointing(true)
            let deadline = ContinuousClock.now + .seconds(3)
            while screen.currentDraft == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            screen.input = "Make day 2 shorter"
            screen.composerAttachments = [ComposerAttachment(id: UUID(), content: .visualPin(
                VisualPin(title: title, version: reference.digest, label: "Day 2 card", selector: "section:nth-of-type(2)")))]
        }
    }
}

#Preview("Inline and earlier versions") {
    ChatScreenPreview(pills: .none) { PreviewVisualRows(.rows) }
}

#Preview("Visual viewer with pins") {
    ChatScreenPreview(pills: .none) { PreviewVisualRows(.viewer) }
}
#endif
