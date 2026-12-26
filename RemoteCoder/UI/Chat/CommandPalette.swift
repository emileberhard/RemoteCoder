import SwiftUI

@MainActor
struct CommandPaletteCatalog {
    fileprivate enum Item: Sendable {
        case conversation(ConversationSidebarRow)
        case folder(FavoriteFolder)
        case model(ModelOption)
        case command(ChatCommand)
    }

    fileprivate struct Entry: Sendable {
        let item: Item
        let title: String
        let detail: String
    }

    let restoresComposerFocus: Bool
    fileprivate let actions: ChatWindowActions
    fileprivate let entries: [Entry]

    init(actions: ChatWindowActions, restoresComposerFocus: Bool) {
        self.restoresComposerFocus = restoresComposerFocus
        let conversations = actions.unfoldedConversationRows().map { row in
            Entry(item: .conversation(row), title: row.title, detail: "\(row.workingDirectory) \(row.hostName)")
        }
        let folders = actions.favoriteFolders.map { folder in
            Entry(item: .folder(folder), title: folder.displayPath, detail: "Folder \(folder.hostName)")
        }
        let models = actions.models.map { model in
            Entry(item: .model(model), title: model.pickerTitle, detail: "Model")
        }
        let commands = ChatCommand.allCases
            .filter { $0.appearsInPalette && actions.isEnabled($0) }
            .map { Entry(item: .command($0), title: $0.title(in: actions), detail: "Command") }
        self.actions = actions
        entries = conversations + folders + models + commands
    }

    fileprivate func run(_ entry: Entry) {
        switch entry.item {
        case .conversation(let row): actions.selectConversation(row.address)
        case .folder(let folder): actions.selectFavorite(folder)
        case .model(let model): actions.selectModel(model)
        case .command(let command): actions.run(command)
        }
    }
}

struct CommandPalette: View {
    let catalog: CommandPaletteCatalog
    let cancel: () -> Void
    let dismiss: () -> Void
    @State private var query = ""
    @State private var candidates: [CommandPaletteCandidate<Int>]?
    @State private var results: (query: String, indices: [Int])
    @State private var submitWhenReady = false
    @State private var selection: Int?
    @FocusState private var isFieldFocused: Bool

    private nonisolated static let resultLimit = 50
    private static let maximumListHeight: CGFloat = 380

    init(catalog: CommandPaletteCatalog, cancel: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.cancel = cancel
        self.catalog = catalog
        self.dismiss = dismiss
        let first = Array(catalog.entries.indices.prefix(Self.resultLimit))
        _results = State(initialValue: ("", first))
        _selection = State(initialValue: first.first)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.13)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { submitWhenReady = false; cancel() }
                .accessibilityHidden(true)
            card
                .padding(.horizontal, 24)
                .padding(.top, 44)
                .padding(.bottom, 16)
        }
        .task {
            let index = await Self.index(catalog.entries)
            if !Task.isCancelled { candidates = index }
        }
        .task(id: candidates == nil ? nil : query) { [query] in
            guard let candidates, query != results.query else { return }
            let ranked = await Self.rank(query, in: candidates)
            guard !Task.isCancelled, query == self.query else { return }
            results = (query, ranked)
            selection = ranked.first
            if submitWhenReady, let first = ranked.first { run(first) }
            submitWhenReady = false
        }
    }

    private var queryText: Binding<String> {
        Binding(get: { query }, set: { value in
            if value != query { submitWhenReady = false }
            query = value
        })
    }

    private var card: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Go to a conversation, folder, model or command", text: queryText)
                    .textFieldStyle(.plain)
                    .scaledFont(.title3)
                    .focused($isFieldFocused)
                    .onSubmit(runSelection)
                    .onKeyPress(.upArrow) { moveSelection(by: -1) }
                    .onKeyPress(.downArrow) { moveSelection(by: 1) }
                    .onKeyPress(.escape) {
                        submitWhenReady = false
                        cancel()
                        return .handled
                    }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            Divider()
            if results.indices.isEmpty {
                Text("No results")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(14)
            } else {
                resultList(results.indices)
                    .disabled(results.query != query)
            }
        }
        .scaledFrame(maxWidth: 560)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(Color.appHairline).allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.16), radius: 15, y: 7)
        .defaultFocus($isFieldFocused, true)
        .onAppear { isFieldFocused = true }
    }

    private func resultList(_ results: [Int]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(results, id: \.self) { index in
                        Button { run(index) } label: {
                            CommandPaletteRow(entry: catalog.entries[index], actions: catalog.actions, isSelected: index == selection)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: Self.maximumListHeight)
            .onChange(of: selection) { _, selection in
                if let selection { proxy.scrollTo(selection) }
            }
        }
    }

    private func moveSelection(by step: Int) -> KeyPress.Result {
        guard results.query == query, !results.indices.isEmpty else { return .handled }
        let current = selection.flatMap(results.indices.firstIndex(of:)) ?? 0
        selection = results.indices[min(max(current + step, 0), results.indices.count - 1)]
        return .handled
    }

    private func runSelection() {
        if results.query != query {
            submitWhenReady = true
        } else if let selection {
            run(selection)
        }
    }

    private func run(_ index: Int) {
        let entry = catalog.entries[index]
        submitWhenReady = false
        dismiss()
        catalog.run(entry)
    }

    @concurrent
    private nonisolated static func index(_ entries: [CommandPaletteCatalog.Entry]) async -> [CommandPaletteCandidate<Int>] {
        entries.enumerated().map { index, entry in
            CommandPaletteCandidate(id: index, title: entry.title, detail: entry.detail)
        }
    }

    @concurrent
    private nonisolated static func rank(_ query: String, in candidates: [CommandPaletteCandidate<Int>]) async -> [Int] {
        CommandPaletteSearch.results(for: query, in: candidates, limit: resultLimit)
    }
}

private struct CommandPaletteRow: View {
    @Environment(\.chatKeyboardShortcuts) private var shortcuts
    let entry: CommandPaletteCatalog.Entry
    let actions: ChatWindowActions
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            icon
                .scaledFrame(width: 20, height: 20)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .scaledFont(.body)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .scaledFont(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 12)
            if isChecked {
                Image(systemName: "checkmark")
                    .accessibilityLabel("Current")
            }
            if case .conversation(let row) = entry.item {
                Text(row.sidebarDate, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .scaledFont(.callout)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            } else if let shortcut {
                Text(shortcut)
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.appSelectedFill : .clear, in: .rect(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if isSelected {
                Capsule().fill(.tint).frame(width: 3).padding(.vertical, 7)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var icon: some View {
        switch entry.item {
        case .conversation(let row):
            Image(row.provider.markImage).resizable().scaledToFit().scaledFrame(width: 15, height: 15)
        case .folder: Image(systemName: "folder")
        case .model: Image(systemName: "sparkles")
        case .command(let command): Image(systemName: command.systemImage)
        }
    }

    private var subtitle: String? {
        switch entry.item {
        case .conversation(let row): row.showsHostLabel ? "\(row.workingDirectory) · \(row.hostName)" : row.workingDirectory
        case .folder(let folder): folder.hostName
        case .model: "Model"
        case .command: nil
        }
    }

    private var isChecked: Bool {
        switch entry.item {
        case .model(let model): model.id == actions.selectedModelID
        case .command(let command): actions.isOn(command) == true
        case .conversation(let row): row.address == actions.conversation
        case .folder: false
        }
    }

    private var shortcut: String? {
        guard case .command(let command) = entry.item else { return nil }
        return command.shortcut(in: shortcuts)?.symbols
    }
}
