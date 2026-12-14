import SwiftUI

struct MessageActions {
    let fork: ((ChatMessage) -> Void)?
    let edit: ((ChatMessage) -> Void)?
    let count: ((ChatMessage) -> Void)?
    let selectText: ((String) -> Void)?
}

struct MessageActionStrip: ViewModifier {
    let controls: MessageActionControls?
    @State private var hovered = false

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
            if let controls, controls.target.showsActions(editable: controls.actions.edit != nil) {
                MessageActionButtons(controls: controls, hovered: hovered)
            }
        }
        #if os(macOS)
        .onHover { hovered = $0 }
        #endif
    }
}

struct MessageActionControls {
    let target: MessageActionTarget
    let visual: VisualRow?
    let renderedMessages: RenderedMessageStore
    let actions: MessageActions
}

extension MessageActionTarget {
    var hasText: Bool {
        message.inlineContent != nil || message.text.contains { !$0.isWhitespace }
    }

    func showsActions(editable: Bool) -> Bool {
        message.role == .codex || editable || hasText
    }
}

private struct MessageActionButtons: View {
    private enum Slot { case fork, copy, share, edit, more }
    let controls: MessageActionControls
    let hovered: Bool
    @FocusState private var focused: Slot?
    #if os(macOS)
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    #endif
    @Environment(\.interfaceScale) private var scale
    @Environment(\.visualScreen) private var screen
    @Environment(\.htmlVisualTheme) private var theme
    @State private var feedback = CodeCopyFeedback()

    private var message: ChatMessage { controls.target.message }
    private var isUser: Bool { message.role == .user }

    private func plainText() -> String {
        let target = controls.target
        let renderedMessages = controls.renderedMessages
        if target.fragmentIDs.isEmpty {
            return renderedMessages[message.id]?.plainText ?? message.inlineContent?.plainText ?? message.text
        }
        let fragments = target.fragmentIDs.compactMap { renderedMessages[$0]?.plainText }
        return fragments.count == target.fragmentIDs.count ? fragments.joined(separator: "\n\n") : message.text
    }

    var body: some View {
        let actions = controls.actions
        let visual = controls.visual
        let hasText = controls.target.hasText
        HStack(spacing: 0) {
            if let fork = actions.fork {
                Button { fork(message) } label: {
                    icon("Fork from Here", "arrow.triangle.branch", 14.5)
                }
                .focused($focused, equals: .fork)
            }
            if hasText {
                Button {
                    HapticService.shared.copy(plainText())
                    feedback.show()
                } label: {
                    icon(feedback.isVisible ? "Copied" : "Copy", feedback.isVisible ? "checkmark" : "square.on.square", 13)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(ResponsiveButtonStyle(feedback: nil))
                .focused($focused, equals: .copy)
                .task(id: feedback.generation) {
                    let generation = feedback.generation
                    guard generation > 0 else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    feedback.hide(ifGeneration: generation)
                }
            } else if let visual, let screen, let theme {
                ShareLink(item: HTMLVisualExport(title: visual.title, theme: theme, reference: visual.version.reference,
                                                documents: screen.htmlVisualDocuments), preview: SharePreview(visual.title)) {
                    icon("Share", "square.and.arrow.up", 13.5)
                }
                .focused($focused, equals: .share)
            }
            if let edit = actions.edit {
                Button { edit(message) } label: {
                    icon("Edit as Fork", "square.and.pencil", 14)
                }
                .focused($focused, equals: .edit)
            }
            if !isUser, hasText || actions.count != nil || (visual != nil && screen != nil) {
                AppMenu(trigger: .icon) {
                    if hasText {
                        let markdown = message.markdownSource(renderedText: nil)
                        Button("Copy as Markdown", systemImage: "doc.text") { HapticService.shared.copy(markdown) }
                        if let select = actions.selectText {
                            Button("Select Text", systemImage: "text.cursor") { select(plainText()) }
                        }
                        ShareLink(item: markdown) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                    if let visual, let screen {
                        Button("Open Visual", systemImage: "arrow.up.left.and.arrow.down.right") {
                            screen.openVisual(visual, from: visual.rowID)
                        }
                    }
                    if let count = actions.count {
                        Button("Count Changes from Here", systemImage: ChangesView.sinceSymbol) { count(message) }
                    }
                } label: {
                    icon("More", "ellipsis", 13)
                }
                .menuIndicator(.hidden)
                .focused($focused, equals: .more)
            }
        }
        .buttonStyle(AppControlHaptics.icon)
        #if os(macOS)
        .opacity(visual != nil || hovered || focused != nil || voiceOver ? 1 : 0)
        .padding(isUser ? .trailing : .leading, -6 * scale)
        #else
        .padding(isUser ? .trailing : .leading, -5 * scale)
        #endif
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    private func icon(_ label: LocalizedStringKey, _ symbol: String, _ size: CGFloat) -> some View {
        Image(systemName: symbol)
            .scaledFont(TypeMetrics.symbol(size, weight: .medium))
            .foregroundStyle(.primary.opacity(0.61))
            .scaledFrame(width: min(30, ControlMetrics.minimumTarget), height: ControlMetrics.minimumTarget)
            .contentShape(.rect)
            .accessibilityLabel(label)
    }
}
