import Observation
import SwiftUI

struct ChatBubble: View {
    @State private var menuOwner: ChatBubbleMenuOwner
    @State private var revealsSending = false
    #if os(macOS)
    @Environment(\.transcriptSurfaceActivity) private var surfaceActivity
    #endif
    let message: ChatMessage
    /// Previous presentation remains visible until its replacement is ready.
    let renderedMessages: RenderedMessageStore
    let onFork: ((ChatMessage) -> Void)?
    let onEditAsFork: ((ChatMessage) -> Void)?
    let onCountChanges: ((ChatMessage) -> Void)?
    let deliveryActions: MessageDeliveryActions?
    var onSelectText: ((String) -> Void)? = nil
    var onOpenAttachment: ((MessageAttachment) -> Void)? = nil
    private static let sendingRevealDelay: Duration = .milliseconds(500)

    init(message: ChatMessage, renderedMessages: RenderedMessageStore,
         onFork: ((ChatMessage) -> Void)?, onEditAsFork: ((ChatMessage) -> Void)?, onCountChanges: ((ChatMessage) -> Void)?,
         deliveryActions: MessageDeliveryActions?,
         onSelectText: ((String) -> Void)? = nil, onOpenAttachment: ((MessageAttachment) -> Void)? = nil) {
        self.message = message
        self.renderedMessages = renderedMessages
        self.onFork = onFork
        self.onEditAsFork = onEditAsFork
        self.onCountChanges = onCountChanges
        self.deliveryActions = deliveryActions
        self.onSelectText = onSelectText
        self.onOpenAttachment = onOpenAttachment
        _menuOwner = State(initialValue: ChatBubbleMenuOwner(message: message, renderedMessages: renderedMessages,
            onFork: onFork, onEditAsFork: onEditAsFork, onCountChanges: onCountChanges, deliveryActions: deliveryActions,
            onSelectText: onSelectText))
    }

    var body: some View {
        let _ = PerfBuild.count("bubble.body")
        let _ = menuOwner.update(message: message, renderedMessages: renderedMessages,
            onFork: onFork, onEditAsFork: onEditAsFork, onCountChanges: onCountChanges, deliveryActions: deliveryActions,
            onSelectText: onSelectText)
        #if os(macOS)
        let _ = surfaceActivity?.recordBody()
        #endif
        messageView
            .transcriptPerfFeature("contextMenu") { view in
                view.modifier(ChatBubbleContextMenu(owner: menuOwner))
            }
    }
}

private extension ChatBubble {
    @ViewBuilder
    var messageView: some View {
        switch message.role {
        case .user:
            if let document = message.inputDocument {
                InputDocumentView(document: document, original: message.text)
            } else {
                HStack {
                    Spacer(minLength: 48)
                    messageContent
                        .padding(14)
                        .themedSurface(cornerRadius: 18, fill: .tinted)
                        .contentShape(RoundedRectangle(cornerRadius: 18))
                }
                .task(id: message.delivery == .sending) {
                    guard message.delivery == .sending, !revealsSending else { return }
                    try? await Task.sleep(for: Self.sendingRevealDelay)
                    if !Task.isCancelled { revealsSending = true }
                }
            }
        case .codex:
            messageContent
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
    }

    var messageContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let delivery = message.delivery, delivery != .sending || revealsSending {
                DeliveryLabel(delivery: delivery, error: message.deliveryError)
            }
            if let replies = message.questionReplies, !replies.isEmpty {
                // A reply envelope shows each answer under the question it answers.
                ForEach(Array(replies.enumerated()), id: \.offset) { _, reply in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Answered: \(reply.question)")
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                        Text(reply.answer)
                            .scaledFont(.body)
                            .foregroundStyle(.primary)
                            .transcriptTextSelection()
                    }
                    .accessibilityElement(children: .combine)
                }
            } else if message.role == .codex {
                PreparedAssistantContent(messageID: message.id, renderedMessages: renderedMessages)
                    .equatable()
            } else if let ids = message.dictationClientIDs {
                VoiceMessageContent(message: message, ids: ids, content: userContent)
                    .id(ids)
            } else {
                userContent
            }

            if let delivery = message.dictationDelivery, !delivery.isEmpty {
                DictationDeliveryChips(delivery: delivery)
            }

            ForEach(Array(message.visualContexts.enumerated()), id: \.offset) { _, context in
                VisualContextChip(context: context)
            }

            let attachments = message.attachments.filter { message.inlineContent == nil || !isPastedText($0) }
            if !attachments.isEmpty {
                SentAttachmentLayout {
                    ForEach(attachments) { attachment in
                        MessageAttachmentChip(attachment: attachment) { onOpenAttachment?(attachment) }
                            .layoutValue(key: SentAttachmentLayout.Photo.self, value: attachment.isPhoto)
                    }
                }
            }
        }
    }

    @ViewBuilder
    var userContent: some View {
        if message.inlineContent != nil {
            if let inline = renderedMessages[message.id]?.inline {
                InlineMessageText(content: inline) { id in
                    if let attachment = message.attachments.first(where: { $0.id == id }) { onOpenAttachment?(attachment) }
                }
                .id(message.id)
            } else {
                Text(" ").scaledFont(.body).accessibilityHidden(true)
            }
        } else if let rendered = renderedMessages[message.id] {
            if !rendered.blocks.isEmpty {
                PreparedMessageText(rendered: rendered, reveal: .settled)
                    .scaledFont(.body)
            }
        } else if !message.text.isEmpty {
            Text(message.text)
                .scaledFont(.body)
                .foregroundStyle(.primary)
                .transcriptTextSelection()
        }
    }

    func isPastedText(_ attachment: MessageAttachment) -> Bool {
        if case .text = attachment.content { return true }
        return false
    }
}

private struct DictationDeliveryChips: View {
    let delivery: [DictationDelivery]
    @State private var selectedOrdinal: Int?

    var body: some View {
        let ordered = delivery.sorted { $0.ordinal < $1.ordinal }
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) { buttons(ordered) }
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) { buttons(ordered) }
                }
            }
            if let selected = ordered.first(where: { $0.ordinal == selectedOrdinal }) {
                detail(selected).scaledFont(.caption)
            }
        }
        .foregroundStyle(.secondary)
    }

    private func buttons(_ ordered: [DictationDelivery]) -> some View {
        ForEach(ordered, id: \.ordinal) { item in
            let expanded = selectedOrdinal == item.ordinal
            Button {
                selectedOrdinal = expanded ? nil : item.ordinal
            } label: {
                Label {
                    if item.mode == .text { Text("Sent as text") }
                    else { Text("Dictation \(item.ordinal + 1)") }
                } icon: {
                    Image(systemName: item.mode == .text ? "text.alignleft" : "waveform")
                }
                .scaledFont(.caption)
                .padding(.horizontal, 8)
                .frame(minHeight: ControlMetrics.minimumTarget)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.mode == .text
                ? Text("Dictation \(item.ordinal + 1), sent as text")
                : Text("Dictation \(item.ordinal + 1)"))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        }
    }

    private func detail(_ item: DictationDelivery) -> Text {
        switch item.mode {
        case .audio: Text("Recording attached to the request.")
        case .file: Text("Recording linked in the request.")
        case .text:
            if let reason = item.reason {
                Text("Dictation \(item.ordinal + 1): \(reasonText(reason))")
            } else {
                Text("The request used the transcript for dictation \(item.ordinal + 1).")
            }
        }
    }

    private func reasonText(_ reason: String) -> Text {
        switch reason {
        case "missing", "unavailable", "uploadUnavailable":
            Text("The recording is no longer available.")
        case "modelUnsupported", "unsupportedRoute":
            Text("This model or route can only use the transcript.")
        case "invalidAudio", "unsupportedFormat":
            Text("The recording format is unsupported.")
        case "clipLimit":
            Text("The recording exceeds the audio limit.")
        case "requestLimit", "providerLimit":
            Text("The message exceeds the audio limit.")
        default:
            Text(verbatim: reason)
        }
    }
}

private struct PreparedAssistantContent: View, Equatable {
    #if os(macOS)
    @Environment(\.transcriptSurfaceActivity) private var surfaceActivity
    #else
    @Environment(\.transcriptRowVisibility) private var rowVisibility
    #endif
    let messageID: UUID
    let renderedMessages: RenderedMessageStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appEnergyPolicy) private var energyPolicy
    @Environment(\.surfaceVisibility) private var surfaceVisibility
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settledReveal = -TimeInterval.infinity

    var body: some View {
        let _ = PerfBuild.count("prepared.body")
        #if os(macOS)
        let _ = surfaceActivity?.recordBody()
        #endif
        let rendered = renderedMessages[messageID]
        let reveal = revealing(rendered)
        Group {
            if let rendered {
                if !rendered.blocks.isEmpty {
                    PreparedMessageText(rendered: rendered, reveal: reveal)
                        .scaledFont(.body)
                }
            } else {
                // A slow first render must not expose raw Markdown, even after
                // the bounded publication wait expires.
                Text(" ").scaledFont(.body).accessibilityHidden(true)
            }
        }
        .contentTransition(.identity)
        #if os(macOS)
        .environment(\.transcriptTextSelectionEnabled, rendered?.isStreaming != true)
        #else
        .environment(\.streamingHaptics, StreamingHapticHandle(store: renderedMessages, messageID: messageID,
                                                              row: rowVisibility))
        .onChange(of: rendered?.isStreaming, initial: true) {
            if allowsReveal, rendered?.isStreaming == true, rowVisibility?.isVisible == true { HapticService.shared.prepareStreaming() }
        }
        .onChange(of: rendered?.revision, initial: true) {
            if reveal.end == nil {
                renderedMessages.dropPendingWordHaptics(for: messageID)
            } else if rowVisibility?.isVisible == true, renderedMessages.hasPendingWordHaptics(for: messageID) {
                HapticService.shared.prepareStreaming()
            }
        }
        .onChange(of: reveal.end == nil) { _, settled in
            if settled { renderedMessages.dropPendingWordHaptics(for: messageID) }
        }
        .onDisappear {
            renderedMessages.dropPendingWordHaptics(for: messageID)
        }
        #endif
        .transcriptPerfFeature("geometryGroup") { $0.geometryGroup() }
        .background {
            if let end = reveal.end {
                StreamingRevealSettlement(end: end) { settledReveal = end }
            }
        }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messageID == rhs.messageID && lhs.renderedMessages === rhs.renderedMessages
    }

    private var allowsReveal: Bool {
        !PerfBuild.isDisabled("reveal") && energyPolicy.animatesDecorations(sceneActive: scenePhase == .active,
            visible: surfaceVisibility.isVisible, reduceMotion: reduceMotion)
    }

    private func revealing(_ rendered: RenderedMessage?) -> StreamingReveal {
        guard let reveal = rendered?.reveal, let end = reveal.end, end > settledReveal, allowsReveal else { return .settled }
        return reveal
    }
}

private struct PreparedMessageText: View {
    let rendered: RenderedMessage
    let reveal: StreamingReveal

    var body: some View {
        Group {
        #if os(macOS) && RC_PERF_HARNESS
        if PerfBuild.isDisabled("markdown") {
            Text(rendered.sourceText)
                .transcriptTextSelection()
        } else {
            MarkdownBlocksView(blocks: rendered.blocks, reveal: reveal)
        }
        #else
        MarkdownBlocksView(blocks: rendered.blocks, reveal: reveal)
        #endif
        }
    }
}

@MainActor
@Observable
final class ChatBubbleMenuOwner {
    private(set) var message: ChatMessage
    @ObservationIgnored private(set) var renderedMessages: RenderedMessageStore
    @ObservationIgnored private(set) var onFork: ((ChatMessage) -> Void)?
    @ObservationIgnored private(set) var onEditAsFork: ((ChatMessage) -> Void)?
    @ObservationIgnored private(set) var onCountChanges: ((ChatMessage) -> Void)?
    @ObservationIgnored private(set) var deliveryActions: MessageDeliveryActions?
    @ObservationIgnored private(set) var onSelectText: ((String) -> Void)?

    init(message: ChatMessage, renderedMessages: RenderedMessageStore, onFork: ((ChatMessage) -> Void)?,
         onEditAsFork: ((ChatMessage) -> Void)?, onCountChanges: ((ChatMessage) -> Void)?,
         deliveryActions: MessageDeliveryActions?, onSelectText: ((String) -> Void)?) {
        self.message = message
        self.renderedMessages = renderedMessages
        self.onFork = onFork
        self.onEditAsFork = onEditAsFork
        self.onCountChanges = onCountChanges
        self.deliveryActions = deliveryActions
        self.onSelectText = onSelectText
    }

    func update(message: ChatMessage, renderedMessages: RenderedMessageStore, onFork: ((ChatMessage) -> Void)?,
                onEditAsFork: ((ChatMessage) -> Void)?, onCountChanges: ((ChatMessage) -> Void)?,
                deliveryActions: MessageDeliveryActions?, onSelectText: ((String) -> Void)?) {
        self.message = message
        self.renderedMessages = renderedMessages
        self.onFork = onFork
        self.onEditAsFork = onEditAsFork
        self.onCountChanges = onCountChanges
        self.deliveryActions = deliveryActions
        self.onSelectText = onSelectText
    }
}

struct ChatBubbleContextMenu: ViewModifier {
    let owner: ChatBubbleMenuOwner
    @Environment(AppThemeStore.self) private var themeStore

    func body(content: Content) -> some View {
        content.contextMenu {
            ChatBubbleOwnedMenu(owner: owner)
        } preview: {
            ChatBubbleOwnedPreview(owner: owner)
                .environment(themeStore)
                .environment(\.transcriptRowPresentation, nil)
                #if DEBUG
                .environment(\.markdownBlockBodyCounter, nil)
                #endif
        }
    }
}

private struct ChatBubbleOwnedMenu: View {
    let owner: ChatBubbleMenuOwner

    var body: some View {
        ChatBubbleMenu(message: owner.message, rendered: owner.renderedMessages[owner.message.id], onFork: owner.onFork,
            onEditAsFork: owner.onEditAsFork, onCountChanges: owner.onCountChanges, deliveryActions: owner.deliveryActions, onSelectText: owner.onSelectText)
    }
}

private struct ChatBubbleOwnedPreview: View {
    let owner: ChatBubbleMenuOwner

    var body: some View {
        ChatBubbleContextPreview(messageID: owner.message.id, text: owner.message.text, inline: owner.message.inlineContent,
            renderedMessages: owner.renderedMessages)
    }
}

struct MessageDeliveryActions {
    let sendNow: ((ChatMessage) -> Void)?
    let edit: (ChatMessage) -> Void
    let remove: (ChatMessage) -> Void
}

private struct DeliveryLabel: View {
    let delivery: ChatMessage.Delivery
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: systemImage)
                .accessibilityLabel(accessibilityLabel)
            if let error {
                Text(error)
            }
        }
        .scaledFont(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch delivery {
        case .sending: "Sending"
        case .pendingSteer: "Steer pending"
        case .steered: "Steered"
        case .queueing: "Queueing"
        case .queued: "Queued"
        case .notSent: "Not sent"
        case .unconfirmed: "Unconfirmed"
        }
    }

    private var systemImage: String {
        switch delivery {
        case .sending: "ellipsis"
        case .pendingSteer: "clock"
        case .steered: "arrow.turn.down.right"
        case .queueing: "ellipsis"
        case .queued: "text.badge.plus"
        case .notSent: "exclamationmark.circle"
        case .unconfirmed: "questionmark.circle"
        }
    }

    private var accessibilityLabel: String {
        switch delivery {
        case .sending: "Sending this message to the agent"
        case .pendingSteer: "Waiting to steer the running turn at its next step"
        case .steered: "Sent as steering into the running turn"
        case .queueing: "Adding to the queue"
        case .queued: "Queued to run as a new turn after the current one"
        case .notSent: "This message was not sent"
        case .unconfirmed: "Delivery of this message is not confirmed"
        }
    }
}

private struct ContextPreviewLayout: Layout {
    static let limit = CGSize(width: 260, height: 320)

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let content = subviews[0].sizeThatFits(ProposedViewSize(width: Self.limit.width, height: nil))
        return CGSize(width: content.width, height: min(content.height, Self.limit.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: Self.limit.width, height: nil))
    }
}

private struct ChatBubbleContextPreview: View {
    let messageID: UUID
    let text: String
    let inline: InlineMessageContent?
    let renderedMessages: RenderedMessageStore

    var body: some View {
        ContextPreviewLayout {
            message
        }
        .clipped()
        .mask {
            GeometryReader { preview in
                VStack(spacing: 0) {
                    Color.black
                    if preview.size.height >= ContextPreviewLayout.limit.height {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 28)
                    }
                }
            }
        }
        .padding(12)
    }

    private var message: some View {
        Group {
            if let inline {
                Text(inline.contextPreview).lineLimit(8)
            } else if let rendered = renderedMessages[messageID] {
                MarkdownBlocksView(blocks: Array(rendered.blocks.prefix(4)), reveal: .settled)
            } else {
                Text(text).lineLimit(8)
            }
        }
        .scaledFont(.callout)
        .foregroundStyle(.primary)
        .multilineTextAlignment(.leading)
    }
}
