import SwiftUI

struct TranscriptSearchFindRequest: Equatable {
    let id = UUID()
    let term: String
    let rowID: String
}

@MainActor
@Observable
final class TranscriptFind {
    enum Direction { case next, previous }

    private(set) var isPresented = false
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            matches = nil
            currentIndex = nil
            preferredRowID = nil
        }
    }
    private(set) var matches: [String]?
    private(set) var currentIndex: Int?
    private(set) var focusRequest: UUID?
    private(set) var locatedRequestID: UUID?
    @ObservationIgnored private var preferredRowID: String?

    var hasMatches: Bool { currentIndex != nil }

    func present() {
        isPresented = true
        focusRequest = UUID()
    }

    func present(_ request: TranscriptSearchFindRequest) {
        query = request.term
        preferredRowID = request.rowID
        locatedRequestID = request.id
        focusRequest = nil
        isPresented = true
    }

    func dismiss(in screen: ChatScreenModel) {
        screen.clearTranscriptHighlight()
        isPresented = false
        focusRequest = nil
        locatedRequestID = nil
        preferredRowID = nil
        query = ""
        matches = nil
        currentIndex = nil
    }

    func show(_ matches: [String], in screen: ChatScreenModel) {
        self.matches = matches
        currentIndex = preferredRowID.flatMap { matches.firstIndex(of: $0) } ?? matches.indices.last
        if matches.isEmpty { screen.clearTranscriptHighlight() }
        else if preferredRowID == nil { revealCurrentMatch(in: screen) }
        preferredRowID = nil
    }

    func move(_ direction: Direction, in screen: ChatScreenModel) {
        guard let currentIndex, let matches else { return }
        let step = direction == .next ? 1 : -1
        self.currentIndex = (currentIndex + step + matches.count) % matches.count
        revealCurrentMatch(in: screen)
    }

    private func revealCurrentMatch(in screen: ChatScreenModel) {
        if let currentIndex, let matches { screen.revealTranscriptRow(matches[currentIndex], highlighted: true) }
    }

    @concurrent
    nonisolated static func matches(for query: String, in items: [ChatStreamItem]) async -> [String] {
        TranscriptSearch.matchingRowIDs(query, in: items)
    }
}

struct TranscriptFindBar: View {
    @Bindable var find: TranscriptFind
    let screen: ChatScreenModel
    @FocusState private var isFieldFocused: Bool

    private struct SearchKey: Equatable {
        let query: String
        let screen: ObjectIdentifier
        let transcript: String
        let location: UUID?
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find in Conversation", text: $find.query)
                .textFieldStyle(.plain)
                #if os(macOS)
                .frame(maxWidth: .infinity)
                #else
                .frame(width: 200)
                #endif
                .focused($isFieldFocused)
                .onSubmit { find.move(.next, in: screen) }
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    find.move(.previous, in: screen)
                    return .handled
                }
                .onKeyPress(.escape) {
                    find.dismiss(in: screen)
                    return .handled
                }
            if !find.query.isEmpty {
                Text(matchStatus)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button("Previous Match", systemImage: "chevron.up") { find.move(.previous, in: screen) }
                .tooltip("Show the previous match")
                .disabled(!find.hasMatches)
            Button("Next Match", systemImage: "chevron.down") { find.move(.next, in: screen) }
                .tooltip("Show the next match")
                .disabled(!find.hasMatches)
            Button("Close Find", systemImage: "xmark.circle.fill") { find.dismiss(in: screen) }
                .tooltip("Close find")
                .foregroundStyle(.secondary)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        #if os(macOS)
        .frame(maxWidth: .infinity)
        .background(.bar, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Divider() }
        #else
        .appGlass(in: .capsule)
        #endif
        .onChange(of: find.focusRequest, initial: true) { isFieldFocused = find.focusRequest != nil }
        .task(id: SearchKey(query: find.query, screen: ObjectIdentifier(screen), transcript: screen.transcriptIdentity, location: find.locatedRequestID)) {
            let query = find.query
            if !query.isEmpty {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled else { return }
            let matches = await TranscriptFind.matches(for: query, in: screen.streamItems)
            guard !Task.isCancelled, find.isPresented, query == find.query else { return }
            find.show(matches, in: screen)
        }
    }

    private var matchStatus: String {
        guard let matches = find.matches else { return "Searching…" }
        guard let currentIndex = find.currentIndex else { return "No matches" }
        return "\(currentIndex + 1) of \(matches.count)"
    }
}

struct TranscriptSearchFindReceiver: View {
    let find: TranscriptFind
    let screen: ChatScreenModel

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: screen.searchFindRequest, initial: true) { _, request in
                guard let request else { return }
                find.present(request)
                screen.consumeSearchFindRequest(request.id)
            }
    }
}
