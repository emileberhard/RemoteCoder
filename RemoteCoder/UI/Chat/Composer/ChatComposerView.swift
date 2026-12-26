import Observation
import PhotosUI
import SpeechKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class ComposerPresentations {
    var editingAttachment: EditingTextAttachment?
    var showPhotoPicker = false
    #if os(iOS)
    var camera: CameraPresentation?

    struct CameraPresentation: Identifiable {
        let id = UUID()
        let screen: ChatScreenModel
        let draft: ComposerDraft
    }

    func presentCamera(for screen: ChatScreenModel, draft: ComposerDraft) {
        camera = CameraPresentation(screen: screen, draft: draft)
    }
    #endif
    var showFileImporter = false
    var showContextWindow = false
    var observationError: ObservationErrorDetails?

    struct ObservationErrorDetails: Identifiable {
        let id = UUID()
        let message: String
    }

    var blocksFocus: Bool {
        #if os(iOS)
        if camera != nil { return true }
        #endif
        return editingAttachment != nil || showPhotoPicker || showFileImporter || showContextWindow || observationError != nil
    }

    func dismiss() {
        editingAttachment = nil
        showPhotoPicker = false
        #if os(iOS)
        camera = nil
        #endif
        showFileImporter = false
        showContextWindow = false
        observationError = nil
    }
}

struct ChatComposerView: View {
    @Bindable var screen: ChatScreenModel
    let focus: ComposerFocus
    @Bindable var presentations: ComposerPresentations
    let onCancelComposerFocus: () -> Void
    let onOpenVoiceMode: (() -> Void)?
    let namespace: Namespace.ID
    let showsSettings: Bool
    let onOpenPendingQuestion: () -> Void
    let modelOptions: [ModelOption]
    let onSelectModel: (ModelOption) -> Void
    let onSend: (ChatScreenModel) async -> Bool
    let onQueue: (ChatScreenModel) async -> Bool
    let fileImportRequest: Int

    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var photoDestination: AttachmentDestination?
    @State private var fileDestination: AttachmentDestination?
    @State private var focusAfterTakeOver = false
    @State private var isInputDropTargeted = false
    @State private var quickDictation: QuickDictation?

    private struct QuickDictation: Equatable {
        let id = UUID()
        let conversation: UUID
        let began = ContinuousClock.now
        var phase = QuickDictationPhase.held(.sends)
    }

    private struct AttachmentDestination {
        let screen: ChatScreenModel
        let draft: ComposerDraft
    }

    private var attachmentDestination: AttachmentDestination? {
        screen.currentDraft.map { AttachmentDestination(screen: screen, draft: $0) }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.interfaceScale) private var interfaceScale
    @Environment(\.isAttachmentDropTargeted) private var isSurfaceDropTargeted
    @Environment(\.surfaceVisibility) private var surfaceVisibility
    @Environment(AppThemeStore.self) private var themeStore

    private enum LayoutMetrics {
        static let surfaceInset: CGFloat = 8
        static let inputSpacing: CGFloat = 2
        static let actionSpacing: CGFloat = 2
    }

    #if os(iOS)
    private enum Presentation: Equatable {
        case focused, compact, recording
    }

    private var presentation: Presentation {
        if showsRecordingBar { return .recording }
        return focus.wrappedValue ? .focused : .compact
    }

    private var isCompact: Bool {
        presentation != .focused
    }
    #endif

    private var showsRecordingBar: Bool {
        screen.target.voice.isRecording && quickDictationPhase == nil && surfaceVisibility.isVisible
    }

    private var quickDictationPhase: QuickDictationPhase? {
        guard let quickDictation, quickDictation.conversation == screen.currentConversationID else { return nil }
        guard case .held(let release) = quickDictation.phase else { return quickDictation.phase }
        guard screen.target.voice.isRecording else { return nil }
        return .held(release == .sends && screen.canSendDictation ? .sends : .edits)
    }

    private var isQuickDictating: Bool {
        quickDictationPhase != nil
    }

    private var surfaceCornerRadius: CGFloat {
        #if os(macOS)
        ComposerMetrics.surfaceRadius * interfaceScale
        #else
        (isCompact ? 34 : 28) * interfaceScale
        #endif
    }

    #if os(iOS)
    private var minimumInlineWidth: CGFloat {
        let maximumActionCount = 4 + (onOpenVoiceMode == nil ? 0 : 1)
        return ControlMetrics.minimumTarget * CGFloat(maximumActionCount + 1) * interfaceScale
            + LayoutMetrics.actionSpacing * CGFloat(maximumActionCount - 2)
            + LayoutMetrics.inputSpacing * 2
    }
    #endif

    private var hidesEmptyRecordingEditor: Bool {
        guard let document = screen.composerDocument,
              screen.isPreparingComposerRecording || (!focus.wrappedValue && !document.recordings.isEmpty) else { return false }
        return !document.hasEditableContent
    }

    #if os(iOS)
    private var inputLayout: ComposerInputLayout {
        ComposerInputLayout(
            allowsInline: isCompact && !dynamicTypeSize.isAccessibilitySize,
            minimumInlineWidth: minimumInlineWidth,
            spacing: LayoutMetrics.inputSpacing
        )
    }
    #endif

    var body: some View {
        #if os(macOS)
        composerSurface
        #else
        ComposerSurfaceLayout(narrows: isCompact && !dynamicTypeSize.isAccessibilitySize,
                              minimumInlineWidth: minimumInlineWidth + LayoutMetrics.surfaceInset * 2) {
            composerSurface
        }
        .animation(reduceMotion ? nil : AppControlMotion.move, value: presentation)
        #endif
    }

    @ViewBuilder
    private var settings: some View {
        if screen.isLoadingConversationSettings {
            #if os(iOS)
            LateContent {
                ProgressView("Loading conversation settings…").scaledFont(.subheadline)
            }
            .frame(maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget)
            .id(screen.transcriptIdentity)
            #else
            LateContent {
                ProgressView().controlSize(.small).accessibilityLabel("Loading conversation settings")
            }
            .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
            #endif
        } else if let reason = screen.newChatModelUnavailableReason {
            UnresolvedModelControls(
                reason: reason,
                models: modelOptions,
                selection: Binding(get: { screen.selectedModel }, set: { $0.map(onSelectModel) }),
                retry: canRetryCodexModels ? { Task { await screen.target.refreshCodexModels() } } : nil
            )
            .padding(.horizontal, 12)
        } else if screen.showsConversationSettings, let selectedModel = screen.selectedModel {
            if showsSettings { settingsControls(selectedModel) }
        } else {
            Button("Retry conversation settings") {
                if let thread = screen.activeConversation { screen.resumeConversation(thread) }
            }
            .frame(maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget)
            .buttonStyle(ResponsiveButtonStyle())
            .composerControlHitRegion()
        }
    }

    private var composerSurface: some View {
        VStack(spacing: 0) {
            #if os(iOS)
            settings
            #endif
            if let reason = screen.missingClaudeGeminiReason {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }
            ConversationSettingsStatus(screen: screen, threadID: screen.activeSessionID)
                .padding(.horizontal, 12)
            if let hold = screen.inputHold {
                Label(hold, systemImage: "pause.circle")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("input-hold")
            }
            LinkedAutomationsStatus(screen: screen)
                .padding(.horizontal, 12)
            if let notice = screen.providerNotice {
                ProviderWarningLabel(text: notice)
                    .scaledFont(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("provider-notice")
            }

            if let warning = screen.target.gatewayWarning {
                dismissibleNotice(warning.message) { screen.target.gatewayWarning = nil }
                    .accessibilityIdentifier("gateway-warning")
            }
            if let notice = screen.sendProgressNotice {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(notice).scaledFont(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .accessibilityIdentifier(screen.isUploadingDictationForSend ? "send-uploading-dictation" : "send-connecting")
            }
            if let reason = screen.sendHeldReason {
                dismissibleNotice(reason) { screen.clearSendHeld() }
                    .accessibilityIdentifier("send-held")
            }
            if let failure = screen.stopFailure {
                dismissibleNotice(failure) { screen.target.dismissStopFailure() }
                    .accessibilityIdentifier("stop-failure")
            }
            if let failure = screen.takeOverFailure {
                dismissibleNotice(failure) { screen.target.dismissTakeOverFailure() }
                    .accessibilityIdentifier("take-over-failure")
            }
            ConversationMetadataStatus(screen: screen)
                .padding(.horizontal, 12)

            if let error = screen.draftErrorMessage ?? screen.composerDocument?.errorMessage {
                ComposerDraftFailureNotice(message: error, retry: screen.draftErrorMessage == nil ? nil : { screen.retryDraft() })
            }
            if let prompt = screen.pendingQuestion {
                PendingQuestionBar(prompt: prompt, action: onOpenPendingQuestion)
                    .composerControlHitRegion()
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
            ComposerAttachmentStrip(screen: screen)
            composerBar
                .disabled(inputDisabled)
            #if os(macOS)
            desktopControls
            #endif
        }
        .animation(reduceMotion ? nil : AppControlMotion.move, value: screen.pendingQuestion?.itemID)
        #if os(iOS)
        .animation(reduceMotion ? nil : AppControlMotion.move, value: ComposerAttachmentStrip.Contents(screen))
        #endif
        .environment(\.providerHealth, screen.target.providerHealth)
        .environment(\.modelSwitching, screen.modelSwitching)
        .padding(.horizontal, LayoutMetrics.surfaceInset)
        .padding(.top, 4)
        #if os(macOS)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ComposerSurface(focus: focus, radius: surfaceCornerRadius))
        #else
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlass(in: .rect(cornerRadius: surfaceCornerRadius))
        #endif
        .containerShape(.rect(cornerRadius: surfaceCornerRadius))
        .overlay { attachmentDropHighlight }
        .sheet(item: $presentations.editingAttachment) { editing in
            PastedTextEditor(text: editing.text) { text in
                editing.screen.updatePastedText(text, attachmentID: editing.attachmentID, in: editing.draft)
            }
            .chatPresentationDiagnostics("sheet-edit-attachment")
        }
        // Above the glass so empty space receives taps, with actual control
        // bounds cut out so their native touch/selection handling stays intact.
        .overlayPreferenceValue(ComposerControlBounds.self) { anchors in
            GeometryReader { geometry in
                let surface = RoundedRectangle(cornerRadius: surfaceCornerRadius)
                    .path(in: CGRect(origin: .zero, size: geometry.size))
                let emptySpace = anchors.reduce(surface) { region, anchor in
                    region.subtracting(Path(geometry[anchor]))
                }
                Color.clear
                    .contentShape(emptySpace)
                    .onTapGesture(perform: focusInputFromSurfaceTap)
                    .allowsHitTesting(screen.currentDraft != nil && !screen.target.voice.isRecording)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .sheet(item: $presentations.observationError) { details in
            NavigationStack {
                ScrollView {
                    Text(details.message)
                        .scaledFont(.footnote.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Live updates error")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            HapticService.shared.play(.disclosure)
                            presentations.observationError = nil
                        }
                    }
                    ToolbarItemGroup(placement: .appBottom) {
                        Button("Copy full error", systemImage: "doc.on.doc") {
                            HapticService.shared.copy(details.message)
                        }
                        Spacer()
                        Button("Retry", systemImage: "arrow.clockwise") {
                            HapticService.shared.play(.buttonPress)
                            presentations.observationError = nil
                            if let threadID = screen.activeSessionID { screen.target.observation.retry(threadID: threadID) }
                        }
                    }
                }
            }
            .chatPresentationDiagnostics("sheet-observation-error")
        }
    }

    private var inputDisabled: Bool { screen.currentDraft == nil || !screen.drafts.acceptsInput }

    #if os(macOS)
    private var desktopControls: some View {
        let showsActions = !showsRecordingBar && !isOpenInOtherClient
        return ComposerControlLayout(target: ControlMetrics.minimumTarget * interfaceScale) {
            HStack(spacing: LayoutMetrics.actionSpacing) {
                if showsActions { leadingActions.disabled(inputDisabled) }
                settings
            }
            HStack(spacing: LayoutMetrics.actionSpacing) {
                conversationIndicators
                if showsActions { trailingActions.disabled(inputDisabled) }
            }
        }
    }
    #endif

    private var canRetryCodexModels: Bool {
        let catalog = screen.target.codexModels
        return catalog.catalog == nil && !catalog.isRefreshing
    }

    private func settingsControls(_ selectedModel: ModelOption) -> some View {
        ConversationSettingsControls(
            models: modelOptions,
            model: Binding(get: { selectedModel }, set: { onSelectModel($0) }),
            reasoning: reasoningSelection,
            speed: speedSelection
        ) {
            #if os(iOS)
            conversationIndicators
            #endif
        }
        .allowsHitTesting(screen.areConversationSettingsReady || screen.activeSessionID == nil)
        #if os(iOS)
        .id(screen.transcriptIdentity)
        #endif
    }

    @ViewBuilder
    private var conversationIndicators: some View {
        if let usage = screen.contextWindowUsage {
            contextWindowButton(usage)
                .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress))
                .foregroundStyle(.primary)
                .composerControlHitRegion()
        }
        observationStatusControl
    }

    private var observationStatusControl: some View {
        let state = screen.target.observation.state(of: screen.activeSessionID)
        let controlWidth: CGFloat = switch state {
        case .attaching, .catchingUp, .failed: ControlMetrics.minimumTarget
        default: 0
        }
        return ZStack {
            switch state {
            case .attaching, .catchingUp:
                LateContent {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Catching up with live updates")
                }
            case .failed(let message):
                Button {
                    dismissSoftwareKeyboard()
                    presentations.observationError = ComposerPresentations.ObservationErrorDetails(message: message)
                } label: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .scaledFont(.system(size: ComposerMetrics.iconSize - 2, weight: .semibold))
                        .foregroundStyle(.red)
                        .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
                        .contentShape(.rect)
                }
                .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress))
                .tooltip("Show live updates error")
                .accessibilityLabel("Live updates error")
                .accessibilityHint("Show full error details and retry options")
                .composerControlHitRegion()
            default:
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .scaledFrame(width: controlWidth, height: ControlMetrics.minimumTarget)
    }

    private var leadingActions: some View {
        HStack(spacing: LayoutMetrics.actionSpacing) {
            attachmentMenu
                .composerControlHitRegion()

            if hidesEmptyRecordingEditor && !screen.isPreparingComposerRecording {
                Button(action: focusInputFromSurfaceTap) {
                    composerIcon("text.cursor")
                }
                .tooltip("Add text")
                .accessibilityLabel("Add text")
                .composerControlHitRegion()
            }
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress))
        .foregroundStyle(.primary)
        .yieldsToQuickDictation(isQuickDictating)
    }

    private var trailingActions: some View {
        HStack(spacing: LayoutMetrics.actionSpacing) {
            stopButton
                .yieldsToQuickDictation(isQuickDictating)

            if let onOpenVoiceMode {
                SlideToConfirmButton(label: "Voice mode", verb: "call", symbol: "phone.fill", tint: .green,
                                     identifier: "composer-voice-mode") {
                    dismissSoftwareKeyboard()
                    Task { @MainActor in onOpenVoiceMode() }
                } face: {
                    composerIcon("phone.and.waveform")
                        .matchedTransitionSource(id: "voice-mode", in: namespace)
                }
                .tooltip("Voice mode")
                .composerControlHitRegion()
                .yieldsToQuickDictation(isQuickDictating)
            }

            micButton
                .disabled(screen.target.realtimeVoice.callOwner != nil && !screen.target.voice.isRecording)
                .composerControlHitRegion()
            ComposerSendControl(screen: screen, send: sendMessage, queue: queueMessage)
                .composerControlHitRegion()
                .yieldsToQuickDictation(isQuickDictating)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress))
        .foregroundStyle(.primary)
        .animation(reduceMotion ? nil : AppControlMotion.move, value: screen.composerStopState == .hidden)
    }

    @ViewBuilder
    private var stopButton: some View {
        if screen.composerStopState != .hidden {
            ComposerStopButton(state: screen.composerStopState, stop: screen.stopTurn)
                .composerControlHitRegion()
                .transition(.scale(scale: 0.8).combined(with: .opacity))
        }
    }

    private func dismissibleNotice(_ message: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            Text(message).scaledFont(.footnote)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress))
                .labelStyle(.iconOnly)
                .frame(minWidth: ControlMetrics.minimumTarget, minHeight: ControlMetrics.minimumTarget)
                .tooltip("Dismiss")
                .composerControlHitRegion()
        }
        .padding(.horizontal, 12)
    }

    private func contextWindowButton(_ usage: ContextWindowUsage) -> some View {
        Button {
            dismissSoftwareKeyboard()
            presentations.showContextWindow = true
        } label: {
            CompactProgressRing(
                progress: usage.usedFraction,
                tint: usage.fillColor,
                diameter: ComposerMetrics.iconSize
            )
            .animation(reduceMotion ? nil : AppControlMotion.move, value: usage)
            .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
            .contentShape(.rect)
        }
        .tooltip("Context window")
        .accessibilityLabel("Context window")
        .accessibilityValue("\(usage.usedPercent) percent full, \(usage.tokensText)")
        .popover(isPresented: $presentations.showContextWindow, arrowEdge: .bottom) {
            ContextWindowPopover(usage: usage)
                .presentationCompactAdaptation(horizontal: .popover, vertical: .sheet)
                .presentationSizing(.fitted)
        }
    }

    private var reasoningSelection: Binding<ReasoningSelection> {
        Binding(get: { screen.reasoningSelection }, set: {
            screen.selectReasoning($0, for: screen.activeSessionID)
        })
    }

    private var speedSelection: Binding<ConversationSpeed?> {
        Binding(get: { screen.speedSelection }, set: {
            if let value = $0 { screen.selectSpeed(value, for: screen.activeSessionID) }
        })
    }

    private var attachmentItems: [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        items.append(ContextMenuItem(title: "Choose from Library", systemImage: "photo.on.rectangle") {
            dismissSoftwareKeyboard()
            photoDestination = attachmentDestination
            presentations.showPhotoPicker = true
        })
        items.append(ContextMenuItem(title: "Paste from Clipboard", systemImage: "doc.on.clipboard", perform: pasteFromClipboard))
        items.append(ContextMenuItem(title: "Choose File", systemImage: "doc") {
            dismissSoftwareKeyboard()
            fileDestination = attachmentDestination
            presentations.showFileImporter = true
        })
        #if os(iOS)
        if SystemCamera.isAvailable {
            items.append(ContextMenuItem(title: "Take Photo", systemImage: "camera") {
                dismissSoftwareKeyboard()
                if let draft = screen.currentDraft { presentations.presentCamera(for: screen, draft: draft) }
            })
        }
        #endif
        return items
    }

    private var attachmentMenu: some View {
        AppActionMenu(title: "Add attachment", items: attachmentItems) {
            composerIcon("plus")
        }
        #if os(macOS)
        .menuIndicator(.hidden)
        #endif
        .tooltip("Add attachment")
        .onChange(of: fileImportRequest) {
            dismissSoftwareKeyboard()
            fileDestination = attachmentDestination
            presentations.showFileImporter = true
        }
        .fileImporter(
            isPresented: $presentations.showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            guard let destination = fileDestination, case .success(let urls) = result else { return }
            destination.screen.handlePickedFiles(urls, for: destination.draft)
        }
        .photosPicker(
            isPresented: $presentations.showPhotoPicker,
            selection: $photoSelection,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current
        )
        #if os(iOS)
        .fullScreenCover(item: $presentations.camera, onDismiss: { focus.wrappedValue = true }) { capture in
            SystemCamera { photo in
                if let photo { capture.screen.attachCameraPhoto(photo, to: capture.draft) }
                presentations.camera = nil
            }
            .ignoresSafeArea()
            .chatPresentationDiagnostics("cover-camera")
        }
        #endif
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty, let destination = photoDestination else { return }
            photoSelection = []
            destination.screen.handlePickedMedia(items, for: destination.draft)
        }
    }

    private func composerIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .symbolRenderingMode(.monochrome)
            .scaledFont(.system(size: ComposerMetrics.iconSize))
            .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
            .contentShape(.rect)
    }

    private var composerBar: some View {
        Group {
            if showsRecordingBar {
                recordingComposerBar
            } else {
                textComposerBar
            }
        }
    }

    private var isOpenInOtherClient: Bool { screen.currentConversationDispatchBlock == .otherClient }

    private var textComposerBar: some View {
        VStack(spacing: 0) {
            if isOpenInOtherClient {
                ComposerTakeOverPanel(
                    activity: screen.currentConversationActivity,
                    isTakingOver: screen.isTakingOverCurrentConversation,
                    takeOver: {
                        focusAfterTakeOver = true
                        screen.takeOverCurrentConversation()
                    }
                )
                .composerControlHitRegion()
                .padding(.top, 4)
                .transition(.blurReplace)
            } else {
                unlockedComposerBar
                    .transition(.blurReplace)
            }
        }
        .animation(reduceMotion ? nil : AppControlMotion.move, value: isOpenInOtherClient)
        .onChange(of: isOpenInOtherClient) { _, locked in
            guard !locked, focusAfterTakeOver else { return }
            focusAfterTakeOver = false
            focus.wrappedValue = true
        }
        .onChange(of: screen.takeOverFailure) { _, failure in
            if failure != nil { focusAfterTakeOver = false }
        }
        .onChange(of: ComposerSends(screen)) { previous, current in
            if previous.screen == current.screen { dismissSoftwareKeyboard() }
        }
    }

    private func dispatchBlockStatus(_ block: ConversationActivity.DispatchBlock) -> some View {
        HStack {
            if let activity = screen.currentConversationActivity {
                ConversationActivityIndicator(state: activity, style: .labeled)
            }
            Spacer()
            Text(block.label)
                .scaledFont(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var unlockedComposerBar: some View {
        VStack(spacing: 0) {
            if let block = screen.currentConversationDispatchBlock {
                if block == .unknown {
                    LateContent(after: .seconds(1)) { dispatchBlockStatus(block) }
                        .id(screen.transcriptIdentity)
                } else {
                    dispatchBlockStatus(block)
                }
            }
            ComposerSlashCommandArea(screen: screen, focus: focus)
            if let document = screen.composerDocument {
                DictationRestoreControl(document: document)
                ComposerRecordingStrip(screen: screen, document: document)
            }
            #if os(macOS)
            writingArea
            #else
            inputLayout {
                leadingActions
                writingArea.yieldsToQuickDictation(isQuickDictating && isCompact)
                trailingActions
            }
            .background(alignment: .bottom) {
                quickDictationBar
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: isQuickDictating)
            .task(id: quickDictation) {
                guard let linger = quickDictation?.phase.linger else { return }
                try? await Task.sleep(for: linger)
                if !Task.isCancelled { quickDictation = nil }
            }
            #endif
        }
        .onChange(of: screen.isPreparingComposerRecording, initial: true) { _, preparing in
            if preparing && screen.composerDocument?.hasEditableContent != true { focus.wrappedValue = false }
        }
    }

    #if os(iOS)
    private var quickDictationBar: some View {
        let phase = quickDictationPhase
        return ZStack {
            if let phase {
                Capsule()
                    .fill(phase.tint)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(GrowsFromTrailingInset(
                        inset: ControlMetrics.minimumTarget * 1.5 * interfaceScale + LayoutMetrics.actionSpacing)))
            }
            if let phase {
                quickDictationStatus(phase)
                    .zIndex(1)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(reduceMotion ? nil : .smooth(duration: 0.2).delay(0.1)),
                        removal: .opacity.animation(reduceMotion ? nil : .easeOut(duration: 0.08))))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: ControlMetrics.minimumTarget * interfaceScale)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: phase)
    }

    private func quickDictationStatus(_ phase: QuickDictationPhase) -> some View {
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                Text(phase.hint)
                Text(phase.shortHint)
            }
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .contentTransition(.identity)
            .layoutPriority(1)
            if phase.isHeld, !dynamicTypeSize.isAccessibilitySize {
                ComposerWaveformView(
                    tint: .white,
                    levels: { screen.target.voice.levels() }
                )
                .frame(height: 26)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 17)
        .padding(.trailing, (ControlMetrics.minimumTarget * 2 + 14) * interfaceScale)
    }
    #endif

    private var writingArea: some View {
        composerInput
            .composerControlHitRegion()
            #if os(macOS)
            .padding(.horizontal, 6 * interfaceScale)
            .padding(.vertical, 7 * interfaceScale)
            #else
            .padding(.horizontal, 12)
            .padding(.vertical, isCompact ? 0 : 10)
            .frame(minWidth: isCompact && !hidesEmptyRecordingEditor ? ControlMetrics.minimumTarget * interfaceScale : nil,
                   maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget * interfaceScale)
            #endif
            .frame(height: hidesEmptyRecordingEditor ? 0 : nil)
            .opacity(hidesEmptyRecordingEditor ? 0 : 1)
            .allowsHitTesting(!hidesEmptyRecordingEditor)
            .accessibilityHidden(hidesEmptyRecordingEditor)
            .accessibilityIdentifier("codex-composer-input")
    }

    @ViewBuilder
    private var composerInput: some View {
        #if os(macOS)
        ComposerTextInput(document: screen.composerDocument, prompt: inputPrompt, focus: focus, actions: inputActions, maximumLines: 8)
            .onChange(of: focus.wrappedValue, initial: true) { _, focused in screen.isComposerFocused = focused }
            .onDisappear { screen.isComposerFocused = false }
        #else
        if let document = screen.composerDocument {
            ComposerTextInput(document: document, prompt: inputPrompt, focus: focus,
                              actions: inputActions, maximumLines: isCompact ? 1 : 6)
                .id(document.id)
                .onChange(of: focus.wrappedValue, initial: true) { _, focused in
                    screen.isComposerFocused = focused
                }
                .onDisappear { screen.isComposerFocused = false }
        } else {
            Text(inputPrompt).scaledFont(.body).foregroundStyle(.secondary)
        }
        #endif
    }

    private var recordingComposerBar: some View {
        HStack(spacing: 10) {
            ComposerWaveformView(
                tint: .white,
                levels: { screen.target.voice.levels() }
            )
            .frame(height: 26)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.leading, 13)

            recordStopButton
        }
        .padding(4)
        .background(Color.composerRecording, in: ConcentricRectangle())
    }

    private func focusInputFromSurfaceTap() {
        guard screen.currentDraft != nil, !screen.target.voice.isRecording, !screen.isPreparingComposerRecording else { return }
        if hidesEmptyRecordingEditor, let document = screen.composerDocument, case .recording = document.content.runs.last {
            document.edit(.append(.init(runs: [.text(" ")])))
        }
        focus.wrappedValue = true
    }

    private var recordStopButton: some View {
        Button {
            screen.micTapStopImmediate()
            Task { await screen.micTapStopAsync() }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.white)
                    .scaledFrame(width: ComposerMetrics.recordStopGlyphSize, height: ComposerMetrics.recordStopGlyphSize)
            }
            .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
            .contentShape(Circle())
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: nil, pressedScale: 0.92, pressedOpacity: 0.9))
        .background(
            Circle().fill(.white.opacity(0.14))
        )
        .overlay(
            Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.8)
        )
        .tooltip("Stop recording")
        .accessibilityLabel("Stop recording")
    }

    private var micButton: some View {
        ComposerDictationButton(
            isTranscribing: screen.target.voice.isTranscribing || screen.isPreparingComposerRecording, phase: quickDictationPhase,
            onTap: startDictation, onHoldBegan: startQuickDictation,
            onHoldMoved: moveQuickDictation, onRelease: finishQuickDictation
        )
    }

    private func startDictation() {
        Task.immediate { await screen.micTapStart() }
        dismissSoftwareKeyboard()
    }

    private func startQuickDictation() {
        Task.immediate { await screen.micTapStart() }
        guard screen.target.voice.isRecording else { return }
        quickDictation = QuickDictation(conversation: screen.currentConversationID)
    }

    private func moveQuickDictation(_ release: QuickDictationRelease) {
        guard case .held(let current) = quickDictation?.phase, current != release else { return }
        quickDictation?.phase = .held(release)
    }

    private func finishQuickDictation(_ release: QuickDictationRelease) {
        guard let held = quickDictation, held.phase.isHeld else { return }
        let voice = screen.target.voice
        guard voice.isRecording else {
            quickDictation = nil
            return
        }
        if release == .sends, voice.recordingStartTime == nil || ContinuousClock.now - held.began < .milliseconds(300) {
            quickDictation = nil
            dismissSoftwareKeyboard()
            return
        }
        let origin = screen
        let shouldSend = release == .sends && origin.canSendDictation
        origin.micTapStopImmediate()
        guard shouldSend else {
            quickDictation = nil
            Task { await origin.micTapStopAsync() }
            return
        }
        quickDictation?.phase = .sending
        Task { @MainActor in
            if await origin.finishHeldDictation() == .readyToSend, await onSend(origin) {
                if quickDictation?.id == held.id { quickDictation = nil }
            } else {
                origin.target.feedbackForCurrentConversation()(.warning)
                if quickDictation == nil || quickDictation?.id == held.id {
                    quickDictation = QuickDictation(conversation: held.conversation, phase: .unsent)
                }
            }
        }
    }

    private func pasteFromClipboard() {
        let shouldDefocus = screen.handlePasteFromClipboard(Pasteboard.composerPaste())
        if shouldDefocus && screen.composerDocument?.hasContent != true { dismissSoftwareKeyboard() }
    }

    private func dismissSoftwareKeyboard() {
        onCancelComposerFocus()
        focus.dismissSoftwareKeyboard()
    }

    private func sendMessage() {
        let origin = screen
        Task { @MainActor in _ = await onSend(origin) }
    }

    private func queueMessage() {
        Task { @MainActor in _ = await onQueue(screen) }
    }

    private var inputPrompt: String {
        screen.canSteerCurrentConversation ? "Guide the next steps…" : "Message…"
    }

    private var inputActions: ComposerInputActions {
        ComposerInputActions(
            send: sendMessage,
            lastSentPrompt: { nil },
            stop: stopRunningTurn,
            attach: { [screen] paste in _ = screen.attachPastedContent(paste) },
            openPastedText: { id in
                guard let draft = screen.currentDraft,
                      let entry = screen.composerDocument?.content.pasted.first(where: { $0.id == id }) else { return }
                dismissSoftwareKeyboard()
                presentations.editingAttachment = EditingTextAttachment(attachmentID: id, text: entry.text, draft: draft, screen: screen)
            },
            dropTargetChanged: { isInputDropTargeted = $0 }
        )
    }

    private func stopRunningTurn() -> Bool {
        guard case .ready(let turn) = screen.composerStopState else { return false }
        screen.stopTurn(turn)
        return true
    }

    private var attachmentDropHighlight: some View {
        let isTargeted = isSurfaceDropTargeted || isInputDropTargeted
        return RoundedRectangle(cornerRadius: surfaceCornerRadius)
            .strokeBorder(themeStore.theme.colors.accentTint, lineWidth: 2)
            .background(themeStore.theme.colors.accentTint.opacity(0.08), in: .rect(cornerRadius: surfaceCornerRadius))
            .opacity(isTargeted ? 1 : 0)
            .animation(reduceMotion ? nil : .smooth(duration: 0.15), value: isTargeted)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// Anchors resolve in the current layout, including keyboard and Dynamic Type
// changes. Subtraction, rather than even-odd holes, keeps overlaps excluded.
private struct ComposerControlBounds: PreferenceKey {
    nonisolated static var defaultValue: [Anchor<CGRect>] { [] }

    nonisolated static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    /// Reserves this control's bounds from the composer's empty-space focus target.
    func composerControlHitRegion() -> some View {
        anchorPreference(key: ComposerControlBounds.self, value: .bounds) { [$0] }
    }

    fileprivate func yieldsToQuickDictation(_ yields: Bool) -> some View {
        opacity(yields ? 0 : 1)
            .allowsHitTesting(!yields)
            .accessibilityHidden(yields)
    }
}

private struct ContextWindowPopover: View {
    let usage: ContextWindowUsage
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                title
                value
            } else {
                HStack(alignment: .firstTextBaseline) {
                    title
                    Spacer(minLength: 8)
                    value
                }
            }
            Gauge(value: usage.usedFraction) { Text("Context window") }
                .gaugeStyle(.accessoryLinearCapacity)
                .labelsHidden()
                .tint(usage.fillColor)
                .accessibilityHidden(true)
            Text(usage.tokensText)
                .scaledFont(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
            Label("Compacts automatically when nearly full", systemImage: "rectangle.compress.vertical")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
        .padding(16)
        .frame(idealWidth: dynamicTypeSize.isAccessibilitySize ? nil : 280, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var title: some View {
        Text("Context window").scaledFont(.subheadline)
    }

    private var value: some View {
        Text("\(usage.usedPercent)% full")
            .scaledFont(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(usage.fillColor)
            .contentTransition(.numericText())
    }
}

private extension ContextWindowUsage {
    var fillColor: Color {
        switch usedPercent {
        case 90...: .red
        case 75..<90: Color("UsageLow")
        default: .primary
        }
    }
}

struct ComposerAttachmentStrip: View {
    let screen: ChatScreenModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct Contents: Equatable {
        let tileIDs: [UUID]
        let pendingCount: Int

        @MainActor init(_ screen: ChatScreenModel) {
            tileIDs = screen.recoverableDictations.map(\.id) + screen.composerAttachments.map(\.id)
            pendingCount = screen.currentDraft.map { screen.target.fileImports.pendingCount(for: $0.id) } ?? 0
        }
    }

    var body: some View {
        let state = Contents(screen)
        VStack(spacing: 0) {
            if !state.tileIDs.isEmpty || state.pendingCount > 0 {
                tiles(pendingCount: state.pendingCount)
            }
        }
        .animation(reduceMotion ? nil : AppControlMotion.move, value: state)
    }

    private func tiles(pendingCount: Int) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(0..<pendingCount, id: \.self) { _ in
                    PendingComposerImportTile()
                }
                ForEach(screen.recoverableDictations) { dictation in
                    RecoverableDictationTile(
                        dictation: dictation,
                        transcribeAction: { screen.transcribeRecoverableDictation(dictation.id) },
                        deleteAction: { screen.deleteRecoverableDictation(dictation.id) }
                    )
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
                ForEach(screen.composerAttachments) { attachment in
                    if let pin = attachment.visualPin {
                        let number = screen.composerAttachments.prefix { $0.id != attachment.id }
                            .filter { $0.visualPin?.title.utf8.elementsEqual(pin.title.utf8) == true }.count + 1
                        Button { screen.removeAttachment(attachment) } label: {
                            Label("\(number) · \(pin.label)", systemImage: "pin")
                                .lineLimit(1).padding(.horizontal, 12).padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Pin \(number), \(pin.label)")
                        .accessibilityHint("Removes pin")
                        .transition(.opacity)
                    } else if let content = ComposerMediaTile.Content(attachment.content) {
                        ComposerMediaTile(attachment: content,
                            stagedCopy: attachment.file.flatMap(screen.target.fileImports.stagedCopy),
                            uploadState: screen.fileUploads[attachment.id],
                            removeAction: { screen.removeAttachment(attachment) },
                            retryAction: { screen.retryUpload(attachment.id) })
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .scrollIndicators(.hidden)
        .environment(\.chatImageSource, ChatImageSource(screen: screen))
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
        .padding(.horizontal, -8)
        .composerControlHitRegion()
        .padding(.bottom, 8)
        .transition(.opacity)
    }
}

private struct RecoverableDictationTile: View {
    let dictation: RecoverableDictation
    let transcribeAction: () -> Void
    let deleteAction: () -> Void
    @InterfaceScaledMetric(relativeTo: .caption) private var height: CGFloat = ComposerMetrics.attachmentTileHeight
    @State private var confirmsDeletion = false

    var body: some View {
        ComposerTile(height: height, removeLabel: "Delete recording", removeAction: { confirmsDeletion = true }) {
            Button(action: transcribeAction) {
                AttachmentTileSummary(symbol: "waveform", title: duration, maximumWidth: height * 2.6, truncation: .middle) {
                    status
                }
                .frame(width: height * 2.6)
                .contentShape(.rect)
            }
            .buttonStyle(ResponsiveButtonStyle())
        }
        .disabled(dictation.status == .transcribing)
        .confirmationDialog("Delete this recording?", isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button("Delete Recording", role: .destructive, action: deleteAction)
        } message: {
            Text("The audio is deleted and cannot be transcribed later.")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, transcribeAction)
        .accessibilityActions {
            if dictation.status != .transcribing {
                Button("Delete") { confirmsDeletion = true }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch dictation.status {
        case .waiting:
            Text(savedState)
                .foregroundStyle(.secondary)
        case .transcribing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Transcribing")
                    .foregroundStyle(.secondary)
            }
        case .failed:
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .fontWeight(.semibold)
                Text("Tap to retry")
            }
            .foregroundStyle(.red)
        }
    }

    private var duration: String {
        dictation.recording.duration.formatted(.time(pattern: .minuteSecond))
    }

    private var savedState: String {
        dictation.recording.wasInterrupted ? "Interrupted" : "Not transcribed"
    }

    private var accessibilityLabel: String {
        let status = switch dictation.status {
        case .waiting: savedState
        case .transcribing: "Transcribing"
        case .failed(let message): "Transcription failed, \(message)"
        }
        return "Recording, \(duration), \(status)"
    }
}

struct ComposerTile<Content: View>: View {
    let height: CGFloat
    let removeLabel: String
    let removeAction: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(height: height)
            .background(.background.secondary, in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            .overlay(alignment: .topTrailing) { removeButton }
    }

    private var removeButton: some View {
        Button(action: removeAction) {
            Image(systemName: "xmark")
                .scaledFont(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .scaledFrame(width: ComposerMetrics.removeBadgeDiameter, height: ComposerMetrics.removeBadgeDiameter)
                .background(.black.opacity(0.55), in: .circle)
                .padding(5)
                .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget, alignment: .topTrailing)
                .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: nil))
        .tooltip(LocalizedStringKey(removeLabel))
        .accessibilityLabel(removeLabel)
    }
}

struct ComposerDraftFailureNotice: View {
    let message: String
    let retry: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message).scaledFont(.footnote)
            if let retry {
                Button("Retry saving draft", action: retry)
                    .buttonStyle(ResponsiveButtonStyle())
                    .composerControlHitRegion()
            }
        }
        .foregroundStyle(.red)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .accessibilityIdentifier("composer-draft-error")
    }
}

private struct GrowsFromTrailingInset: Transition {
    let inset: CGFloat

    func body(content: Content, phase: TransitionPhase) -> some View {
        let scale: CGFloat = phase.isIdentity ? 1 : 0.4
        content
            .visualEffect { [inset] view, proxy in
                view.scaleEffect(scale, anchor: UnitPoint(x: 1 - inset / max(proxy.size.width, 1), y: 0.5))
            }
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

extension Color {
    static let composerRecording = Color(red: 0.85, green: 0.20, blue: 0.20)
}

private struct ComposerSends: Equatable {
    let screen: ObjectIdentifier
    let count: Int

    @MainActor init(_ screen: ChatScreenModel) {
        self.screen = ObjectIdentifier(screen)
        count = screen.composerSends
    }
}

private struct DictationRestoreControl: View {
    let document: ComposerDocument

    var body: some View {
        let canRestore = document.dictationRestores.contains { $0.everyone != nil }
        let fallback = document.dictationRestores.lazy.compactMap { range -> String? in
            if case .unavailable(let reason)? = range.clip { return reason }
            return nil
        }.first
        if canRestore || fallback != nil {
            VStack(alignment: .leading, spacing: 6) {
                if canRestore {
                    Button("Restore Everyone", systemImage: "person.2.wave.2") { document.restoreEveryone() }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("restore-everyone")
                }
                if let fallback {
                    Label(fallback, systemImage: "waveform.slash")
                        .foregroundStyle(.secondary)
                }
            }
            .scaledFont(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .composerControlHitRegion()
        }
    }
}
