#if DEBUG
import SwiftUI

enum ChatScreenPreviewComposer {
    case folded, typing
}

struct ChatScreenPreviewPills {
    var changes: ChangesPillContent?
    var agents: ConversationAgentRoster?
    var visuals = VisualCatalog.empty

    static let none = ChatScreenPreviewPills()
    static let sample = ChatScreenPreviewPills(
        changes: ChangesPillContent(view: .lastTurn, count: .known(PreviewFixtures.totals(files: 2, additions: 9, deletions: 1))),
        agents: PreviewFixtures.roster(count: 2, working: false))
}

struct ChatScreenPreviewContext {
    let screen: ChatScreenModel
    let visualDocuments: HTMLVisualDocumentCache
}

extension EnvironmentValues {
    @Entry var chatScreenPreview: ChatScreenPreviewContext?
}

@MainActor
struct ChatScreenPreview<Transcript: View, StatusBar: View>: View {
    private let composer: ChatScreenPreviewComposer
    private let pills: ChatScreenPreviewPills
    private let transcript: Transcript
    private let statusBar: StatusBar
    private let usesCustomStatusBar: Bool
    @State private var preferences: ModelPickerPreferences
    @State private var context: ChatScreenPreviewContext
    @State private var theme: AppThemeStore
    @State private var presentations = ComposerPresentations()
    @State private var changes = ChangeReviewFixture.client().map {
        ChangeReviewFixture.summaryModel(view: .lastTurn, summary: nil, client: $0)
    }
    @State private var pillsHeight: CGFloat = 0
    #if os(iOS)
    @State private var focused = false
    @State private var composerSafeAreaOverlap: CGFloat = 0
    #else
    @FocusState private var focused: Bool
    #endif
    @Namespace private var namespace

    init(composer: ChatScreenPreviewComposer = .folded, pills: ChatScreenPreviewPills = .sample,
         theme: AppThemeID = .caribbeanSunset, @ViewBuilder transcript: () -> Transcript) where StatusBar == EmptyView {
        self.init(composer: composer, pills: pills, theme: theme, usesCustomStatusBar: false,
                  transcript: transcript, statusBar: { EmptyView() })
    }

    init(composer: ChatScreenPreviewComposer = .folded, pills: ChatScreenPreviewPills = .sample,
         theme: AppThemeID = .caribbeanSunset, @ViewBuilder transcript: () -> Transcript,
         @ViewBuilder statusBar: () -> StatusBar) {
        self.init(composer: composer, pills: pills, theme: theme, usesCustomStatusBar: true,
                  transcript: transcript, statusBar: statusBar)
    }

    private init(composer: ChatScreenPreviewComposer, pills: ChatScreenPreviewPills, theme: AppThemeID,
                 usesCustomStatusBar: Bool, @ViewBuilder transcript: () -> Transcript,
                 @ViewBuilder statusBar: () -> StatusBar) {
        self.composer = composer
        self.pills = pills
        self.transcript = transcript()
        self.statusBar = statusBar()
        self.usesCustomStatusBar = usesCustomStatusBar
        guard let defaults = UserDefaults(suiteName: "RemoteCoder.ChatScreenPreview") else {
            preconditionFailure("The chat screen preview needs its own defaults suite")
        }
        let host = GatewayHostConfiguration(id: UUID(), name: PreviewFixtures.hostName, hostname: "127.0.0.1", port: 1,
                                            authToken: "preview", transport: .trustedNetwork)
        HostPreferences.setRemoteHomePath(PreviewFixtures.homePath, hostID: host.id, defaults: defaults)
        let storage = URL.temporaryDirectory.appending(path: "RemoteCoderChatScreenPreview/\(host.id.uuidString)")
        let preferences = ModelPickerPreferences(defaults: defaults)
        _preferences = State(initialValue: preferences)
        #if os(iOS)
        let backgroundExecution = UIKitBackgroundExecution()
        #else
        let backgroundExecution = ForegroundOnlyBackgroundExecution()
        #endif
        let visualServices = HTMLVisualServices(directory: storage.appending(path: "html-visuals"))
        let target = ChatTargetModel(
            host: host, chatDefaults: defaults, modelPickerPreferences: preferences,
            syncedPreferences: SyncedPreferenceStore(defaults: defaults, keys: []),
            voiceCalls: previewVoiceCalls, backgroundExecution: backgroundExecution,
            uploadContinuation: ForegroundUploadContinuation(), gatewayPolicy: .isolated,
            storage: HostStorage(root: storage), htmlVisuals: visualServices,
            dictationVoices: DictationVoiceProfiles(defaults: defaults, directory: storage.appending(path: "voice-profile"),
                                                    history: { nil }))
        let screen = ChatScreenModel(target: target, newChat: UUID())
        screen.workingDirectory = PreviewFixtures.workingDirectory
        screen.selectModel(PreviewFixtures.model, for: nil)
        screen.selectReasoning(.effort(.high), for: nil)
        screen.selectSpeed(.standard, for: nil)
        _context = State(initialValue: ChatScreenPreviewContext(screen: screen, visualDocuments: visualServices.documents))
        _theme = State(initialValue: AppThemeStore(previewing: theme))
    }

    private var screen: ChatScreenModel { context.screen }

    var body: some View {
        ScrollView {
            Group(subviews: transcript) { rows in
                TranscriptLayout {
                    ForEach(rows) { row in
                        row.padding(.vertical, TranscriptLayout.rowInset)
                    }
                    Color.clear.frame(height: 20 + pillsHeight)
                }
            }
            .modifier(TranscriptColumn())
            .padding(.top, 12)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.interactively)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { focused = false }, including: .all)
        .overlay(alignment: .bottom) { statusPills }
        .tint(theme.theme.colors.accentTint)
        #if os(iOS)
        .appFullScreenCover(item: Binding(get: { screen.viewer.presented },
                                          set: { if $0 == nil { screen.closeVisual() } })) { presented in
            VisualViewerCover(screen: screen, opened: presented, composer: VisualViewerCover.Composer(
                modelOptions: [PreviewFixtures.model], onSelectModel: { screen.selectModel($0, for: nil) },
                onSend: { _ in false }, onQueue: { _ in false }, onCancelFocus: {}, onOpenPendingQuestion: {}))
        }
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) { composerInset }
        .safeAreaBar(edge: .top, spacing: 0) { header }
        .background { ThemedAppBackground() }
        .htmlVisualEnvironment()
        .environment(\.htmlVisualSource, HTMLVisualSource(hostID: screen.hostID, documents: screen.htmlVisualDocuments,
                                                          renderer: screen.htmlVisualRenderer, preparation: screen.htmlVisualPreparation))
        .environment(\.visualScreen, screen)
        .environment(\.chatScreenPreview, context)
        #if os(iOS)
        .reasoningPickerOverlay()
        .onGeometryChange(for: CGFloat.self, of: { min(ComposerMetrics.restingSafeAreaOverlap, $0.safeAreaInsets.bottom) }) {
            composerSafeAreaOverlap = $0
        }
        #endif
        .directoryQuickSwitchOverlay(isEnabled: true)
        .environment(\.chromeTransitionNamespace, namespace)
        .environment(preferences)
        .environment(theme)
        .task {
            focused = composer == .typing
        }
    }

    private var header: some View {
        ChatHeader(screen: screen, hostName: PreviewFixtures.hostName, favorites: { [] }, onChooseFolder: {},
                   onSelectFavorite: { _, _ in }) {
            GlassCircleButton(systemImage: "text.justify.leading", symbolSize: 17, feedback: nil) {}
        } trailing: {
            NewChatButton(onNewChat: {}, onNewChatInHome: {})
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    @ViewBuilder private var statusPills: some View {
        Group {
            if usesCustomStatusBar {
                statusBar
            } else {
                HStack(spacing: 8) {
                    if let content = pills.changes, let changes {
                        ChangesPill(changes: changes, content: content, action: {})
                    }
                    if let agents = pills.agents {
                        SubagentsPill(roster: agents, isExpanded: false, action: {})
                            .layoutPriority(1)
                    }
                    if !pills.visuals.visuals.isEmpty {
                        VisualsPill(catalog: pills.visuals, isExpanded: false, action: {})
                            .layoutPriority(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { pillsHeight = $0 }
    }

    private var composerInset: some View {
        ChatComposerView(
            screen: screen, focus: $focused, presentations: presentations, onCancelComposerFocus: {},
            onOpenVoiceMode: voiceModeAction, namespace: namespace, showsSettings: true,
            onOpenPendingQuestion: {}, modelOptions: [PreviewFixtures.model],
            onSelectModel: { screen.selectModel($0, for: nil) },
            onSend: { _ in false }, onQueue: { _ in false }, fileImportRequest: 0
        )
        .padding(.horizontal, 12)
        .padding(.top, 6)
        #if os(macOS)
        .padding(.bottom, 8)
        #else
        .padding(.bottom, focused ? 8 : -composerSafeAreaOverlap)
        #endif
        .scaledFrame(maxWidth: ReadableContentWidth.composer)
        .frame(maxWidth: .infinity)
    }

    private var voiceModeAction: (() -> Void)? {
        #if os(iOS)
        return {}
        #else
        return nil
        #endif
    }
}

@MainActor private let previewVoiceCalls = VoiceCallCenter()

extension ChatScreenPreview where Transcript == ChatScreenPreviewSample, StatusBar == EmptyView {
    init(composer: ChatScreenPreviewComposer = .folded, pills: ChatScreenPreviewPills = .sample,
         theme: AppThemeID = .caribbeanSunset) {
        self.init(composer: composer, pills: pills, theme: theme) { ChatScreenPreviewSample() }
    }
}

struct ChatScreenPreviewSample: View {
    var body: some View {
        PreviewMessage(user: "Uploads give up after one failure on a flaky network. Can they back off and retry?")
        PreviewThought(seconds: 41)
        PreviewMessage(reply: """
        Uploads now retry three times with a growing delay, and each retry resumes from the gateway's offset \
        instead of starting over.

        - `Retry.swift` owns the schedule.
        - The new test covers a third consecutive failure.
        """) {
            if let edits = PreviewFixtures.retryEdits { ReplyEditsView(edits: edits) }
        }
        PreviewMessage(user: "Nice. Ship it once the tests pass.")
        PreviewThought(seconds: 74)
        PreviewMessage(reply: "Tests passed on both platforms. I tagged **4.81.0**; the release is building and I'll confirm when it reaches your phone.")
    }
}

struct PreviewMessage<Below: View>: View {
    @State private var message: ChatMessage
    @State private var renderedMessages: RenderedMessageStore
    private let below: Below

    init(user text: String) where Below == EmptyView {
        self.init(ChatMessage(role: .user, text: text), below: EmptyView())
    }

    init(reply text: String) where Below == EmptyView {
        self.init(ChatMessage(role: .codex, text: text), below: EmptyView())
    }

    init(reply text: String, @ViewBuilder below: () -> Below) {
        self.init(ChatMessage(role: .codex, text: text), below: below())
    }

    private init(_ message: ChatMessage, below: Below) {
        let renderedMessages = RenderedMessageStore()
        renderedMessages.renderNow([message])
        _message = State(initialValue: message)
        _renderedMessages = State(initialValue: renderedMessages)
        self.below = below
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChatBubble(message: message, renderedMessages: renderedMessages, onFork: nil, onEditAsFork: nil,
                       onCountChanges: nil, deliveryActions: nil)
                .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
            below
        }
    }
}

struct PreviewThought: View {
    let seconds: Int

    var body: some View {
        AgentTimelineHeader(timeline: timeline, onToggle: {})
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var timeline: JobTimeline {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let event = JobTimelineEvent(id: "event", sequence: 0, kind: .toolCall, title: "Ran tests", subtitle: nil,
                                     timestamp: start, details: [])
        return JobTimeline(id: "thought-\(seconds)", startedAt: start, anchorDate: start,
                           completedAt: start.addingTimeInterval(TimeInterval(seconds)), isLive: false,
                           isExpanded: false, events: [event])
    }
}

enum PreviewFixtures {
    static let hostName = "mac-mini"
    static let homePath = "/Users/dev"
    static let workingDirectory = "/Users/dev/RemoteCoder"
    static let model = ModelOption(
        id: "gpt-6-sol", displayName: "GPT-6 Sol", reasoningEfforts: [.low, .medium, .high, .xhigh],
        supportsFastMode: true, supportsDaybreakBlue: false, acceptsImages: true,
        provider: .codex, modelProvider: nil, isListed: true)

    static func roster(count: Int, working: Bool) -> ConversationAgentRoster {
        let agents = (0..<count).map { index -> String in
            let state = working && index == 0 ? "working" : "completed"
            return #"{"id":"agent-\#(index)","ownerThreadId":"root","threadId":"agent-\#(index)","title":"Agent \#(index)","state":"\#(state)","lastActiveAt":\#(index),"capabilities":{"openConversation":true,"stop":false}}"#
        }
        do {
            return ConversationAgentRoster(agents: try JSONDecoder().decode(
                [ConversationAgent].self, from: Data("[\(agents.joined(separator: ","))]".utf8)))
        } catch {
            preconditionFailure("Agent fixture does not decode: \(error)")
        }
    }

    static func totals(files: Int, additions: Int, deletions: Int, unlistedFiles: Int = 0) -> ChangeTotals {
        ChangeTotals(counted: (0..<files).map { index -> ChangeTotals.Lines? in
            ChangeTotals.Lines(additions: index == 0 ? additions : 0, deletions: index == 0 ? deletions : 0)
        }, unlistedFiles: unlistedFiles, isComplete: true)
    }

    static func visuals(_ titles: [(String, versions: Int)], complete: Bool) -> VisualCatalog {
        var index = 0
        func version() -> VisualVersion {
            index += 1
            let digest = String(format: "%064x", index)
            guard let reference = HTMLVisualReference(url: URL(string: "rc-visual:\(digest)") ?? URL(fileURLWithPath: "/")) else {
                preconditionFailure("Visual fixture digest is invalid")
            }
            return VisualVersion(reference: reference, itemID: "item-\(index)")
        }
        let visuals = titles.map { title, versions in
            Visual(title: title, earlier: (1..<max(versions, 1)).map { _ in version() }, latest: version())
        }
        return VisualCatalog(visuals: visuals, coversNewestHistory: true, coversOldestHistory: complete)
    }

    static func edit(_ path: String, _ diff: String,
                     kind: CodexAppServerV2.PatchChangeKind = .update(movePath: nil)) -> CodexAppServerV2.FileUpdateChange {
        .init(path: workingDirectory + "/" + path, kind: kind, diff: diff)
    }

    static func replyEdits(_ items: [[CodexAppServerV2.FileUpdateChange]], incomplete: Bool = false) -> ReplyEdits? {
        let turnID = UUID().uuidString
        var turn = ConversationState.Turn(id: turnID)
        let ids = items.indices.map { "\(turnID)-\($0)" }
        for (index, changes) in items.enumerated() {
            turn.items[ids[index]] = .init(value: .fileChange(id: ids[index], changes: changes, status: .completed),
                                           completed: true, detailed: true)
        }
        turn.order = ids
        turn.terminal = true
        turn.terminalStatus = .completed
        return ReplyEdits(threadID: "preview", turn: turn, ids: ids, prompt: "Preview", incomplete: incomplete)
    }

    static let retryEdits = replyEdits([[
        edit("Core/Sources/RemoteCoderCore/Uploads/Retry.swift", """
        @@ -14,6 +14,8 @@ struct Retry {
        -    static let attempts = 1
        +    static let attempts = 3
        +    static let backoff: Duration = .milliseconds(400)
        +
             func run(_ upload: Upload) async throws {

        """),
        edit("Core/Tests/RemoteCoderCoreTests/Uploads/RetryTests.swift", """
        import Testing

        @Test func thirdFailureSurfaces() async {
            await #expect(throws: UploadError.self) { try await Retry().run(.failing(times: 3)) }
        }

        """, kind: .add),
    ]])
}

#Preview("Chat") {
    ChatScreenPreview()
}

#Preview("Chat · typing") {
    ChatScreenPreview(composer: .typing)
}
#endif
