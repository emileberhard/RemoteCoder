import Foundation
import OSLog

@MainActor
protocol TurnDispatchHost: AnyObject {
    var isRetired: Bool { get }
    var dispatchModelCatalog: CodexModelCatalog? { get }
    func feedbackForCurrentConversation() -> (HapticEvent) -> Void
    func presentFailure(_ message: String, conversationID: UUID)
    func turnsChanged(_ change: TurnRegistryChange)
    func synchronizeConversationActivity()
    func retireGatewayJob(threadID: String, turnID: String?, jobID: String)
    func startActivityRefresh()
    func reconcileInputDelivery(threadID: String) async
    func readHistory(ofCreatedThread threadID: String)
    func threadStarted(_ thread: CodexAppServerV2.Thread, session: ConversationSession, settingsRevision: UInt64,
                       requestedServiceTier: CodexAppServerV2.ServiceTierOverride?, admittedSettings: TurnDispatcher.Settings?) async
    func selectionIsCurrent(revision: UInt64, threadID: String) -> Bool
    func queueSupport(threadID: String) async -> Bool?
    func switchedConversation(threadID: String) -> ConversationSwitchHeader?
    func switchSelectionConflicted(threadID: String)
}

extension TurnDispatchHost {
    var dispatchModelCatalog: CodexModelCatalog? { nil }
}

@MainActor
final class TurnDispatcher {
    struct Settings {
        let model: ModelOption
        let reasoning: ReasoningSelection
        let serviceTier: CodexAppServerV2.ServiceTierOverride?
        let speedState: ConversationSpeedState
        let workingDirectory: String?
        let selectionRevision: UInt64

        func admitted(to thread: CodexAppServerV2.Thread, catalog: CodexModelCatalog? = nil) -> Self {
            let provider = AgentProvider.provider(forThreadID: thread.id)
            let modelProvider = ThreadModelProvider(thread.modelProvider, provider: provider)
            let id = thread.model ?? model.id
            let changedRoute = provider != model.provider || id != model.id ||
                modelProvider?.externalID != model.modelProvider?.id
            let effort = thread.reasoningEffort.flatMap { ReasoningEffort(rawValue: $0.rawValue) }
            let speed = thread.extra?.speedSelection
            let resolved: ModelOption
            if changedRoute {
                resolved = (provider == .claude && modelProvider?.externalID == nil ? ClaudeModelCatalog.model(for: id, in: catalog) : nil)
                    ?? .unlisted(id: id, modelProvider: modelProvider?.modelProvider,
                        reportedEffort: effort, reportedSpeed: speed, provider: provider)
            } else {
                resolved = model
            }
            let admittedSpeed = changedRoute ? .readback(speed, remembered: speed) : speedState.reading(thread.extra)
            return Self(model: resolved,
                reasoning: !changedRoute && reasoning == .automatic ? .automatic
                    : effort.map(ReasoningSelection.effort) ?? (changedRoute ? .automatic : reasoning),
                serviceTier: speed == nil ? (changedRoute ? .clear : serviceTier) : admittedSpeed.tierOverride(for: resolved),
                speedState: admittedSpeed,
                workingDirectory: workingDirectory, selectionRevision: selectionRevision)
        }
    }

    struct Submission {
        let draft: ComposerDraft
        let conversationID: UUID
        let userMessageID: UUID
        let input: ConversationInput
        let interactionMode: CodexInteractionMode
        let settings: Settings
    }

    enum ThreadTarget: Equatable {
        case existing(String)
        case start
        case fork(NewChatSetup.ForkPoint)

        var threadID: String? {
            if case .existing(let id) = self { id } else { nil }
        }
    }

    struct FollowUp {
        let conversationID: UUID
        let draft: ComposerDraft
        let settings: Settings
    }

    private struct StoppedTurn {
        enum Outcome { case pending, succeeded, failed }

        let id = UUID()
        let turn: RunningTurn
        let followUp: FollowUp?
        var outcome = Outcome.pending
        var completed = false
        var continuing = false
    }

    private enum QueueSelection { case receipt(UUID), first }

    private weak var host: (any TurnDispatchHost)?
    private let gateway: GatewayClient
    private let turns: TurnRegistry
    private let stops: TurnStops
    private let conversations: ConversationSessions
    private let sessionIndex: ConversationIndex
    private let metadata: ConversationMetadataService
    private let drafts: ComposerDraftStore
    private let logger = AppLogger(category: "TurnDispatcher")
    private let tasks = OwnedTasks<UUID>()
    private let queueReads = OwnedTasks<String>()
    private var acceptsWork = true
    private var queueChangeTails: [String: UUID] = [:]
    private var stoppedTurns: [RunningTurn: StoppedTurn] = [:]
    private var inflightSteers: [RunningTurn: Int] = [:]
    private var historyAwaitingFirstTurns: Set<RunningTurn> = []

    init(host: any TurnDispatchHost, gateway: GatewayClient, turns: TurnRegistry, stops: TurnStops,
         conversations: ConversationSessions, sessionIndex: ConversationIndex, metadata: ConversationMetadataService,
         drafts: ComposerDraftStore) {
        self.host = host
        self.gateway = gateway
        self.turns = turns
        self.stops = stops
        self.conversations = conversations
        self.sessionIndex = sessionIndex
        self.metadata = metadata
        self.drafts = drafts
    }

    private var isClosed: Bool { !acceptsWork || (host?.isRetired ?? true) }

    @discardableResult
    func cancelAll() -> [Task<Void, Never>] {
        clearStoppedTurns()
        historyAwaitingFirstTurns.removeAll()
        return tasks.cancelAll() + queueReads.cancelAll()
    }

    private func clearStoppedTurns() {
        for stopped in stoppedTurns.values {
            if let followUp = stopped.followUp { unlock(conversationID: followUp.conversationID, sessionID: stopped.turn.threadID) }
        }
        stoppedTurns.removeAll()
    }

    func quiesce() {
        acceptsWork = false
        clearStoppedTurns()
        historyAwaitingFirstTurns.removeAll()
        tasks.quiesce()
        queueReads.quiesce()
    }

    func drain() async {
        await tasks.drain()
        await queueReads.drain()
    }

    func resume() {
        acceptsWork = true
        tasks.resume()
        queueReads.resume()
    }

    func stop(_ turn: RunningTurn, followUp: FollowUp?, feedback: @escaping (HapticEvent) -> Void) {
        guard !isClosed, !stops.isStopping(turn) else { return }
        let key = Self.normalized(turn)
        if let previous = stoppedTurns[key] {
            guard previous.outcome != .pending, !previous.continuing else { return }
            finishStoppedTurn(key, id: previous.id)
        }
        logger.notice("stop requested thread=\(turn.threadID) turn=\(turn.turnID)")
        let stopped = StoppedTurn(turn: turn, followUp: followUp)
        stoppedTurns[key] = stopped
        if let followUp { lock(conversationID: followUp.conversationID, sessionID: turn.threadID) }
        tasks.start(UUID()) { [self] in
            do {
                try Task.checkCancellation()
                guard !isClosed else { return }
                try await stops.stop(turn)
                try Task.checkCancellation()
                guard !isClosed else { return }
                if stoppedTurns[key]?.id == stopped.id { stoppedTurns[key]?.outcome = .succeeded }
                host?.startActivityRefresh()
            } catch is CancellationError {
                if stoppedTurns[key]?.id == stopped.id { stoppedTurns[key]?.outcome = .failed }
            } catch {
                logger.error("stop refused thread=\(turn.threadID) turn=\(turn.turnID) error=\(error.localizedDescription)")
                if stoppedTurns[key]?.id == stopped.id { stoppedTurns[key]?.outcome = .failed }
                continueStoppedTurn(key)
                guard !isClosed else { return }
                if case .turnNotRunning = (error as? GatewayRPCFailure)?.kind {
                    host?.startActivityRefresh()
                    return
                }
                feedback(.error)
                stops.fail(turn, message: Self.stopFailureMessage(error))
            }
            continueStoppedTurn(key)
        }
    }

    func turnCompleted(threadID: String, turnID: String) {
        let key = Self.normalized(RunningTurn(threadID: threadID, turnID: turnID))
        if historyAwaitingFirstTurns.remove(key) != nil { host?.readHistory(ofCreatedThread: threadID) }
        stoppedTurns[key]?.completed = true
        continueStoppedTurn(key)
    }

    private func continueStoppedTurn(_ key: RunningTurn) {
        guard let stopped = stoppedTurns[key], !stopped.continuing, inflightSteers[key] == nil else { return }
        if stopped.outcome == .failed {
            finishStoppedTurn(key, id: stopped.id)
            return
        }
        guard stopped.completed, stopped.outcome == .succeeded, !isClosed else { return }
        stoppedTurns[key]?.continuing = true
        guard let followUp = stopped.followUp else { finishStoppedTurn(key, id: stopped.id); return }
        tasks.start(UUID()) { [self] in
            defer { finishStoppedTurn(key, id: stopped.id) }
            let session = await conversations.session(conversationID: followUp.conversationID, threadID: key.threadID)
            guard !isClosed, !Task.isCancelled, stoppedTurns[key]?.id == stopped.id,
                  turns.turn(forThread: key.threadID) == nil else { return }
            if let steers = await session.takeDiscardedSteers(of: stopped.turn.turnID) {
                guard !isClosed, !Task.isCancelled, stoppedTurns[key]?.id == stopped.id else {
                    await session.submissionFailed(steers.message.id, failure: .notDispatched)
                    return
                }
                startTurn(Submission(draft: followUp.draft, conversationID: followUp.conversationID,
                    userMessageID: steers.message.id, input: steers.input, interactionMode: .text,
                    settings: followUp.settings), in: .existing(key.threadID))
            } else if await host?.queueSupport(threadID: key.threadID) == true {
                guard !isClosed, !Task.isCancelled, stoppedTurns[key]?.id == stopped.id else { return }
                startQueued(.first, conversationID: followUp.conversationID, threadID: key.threadID, settings: followUp.settings)
            }
        }
    }

    private func finishStoppedTurn(_ key: RunningTurn, id: UUID) {
        guard let stopped = stoppedTurns[key], stopped.id == id else { return }
        stoppedTurns[key] = nil
        if let followUp = stopped.followUp { unlock(conversationID: followUp.conversationID, sessionID: stopped.turn.threadID) }
    }

    private static func normalized(_ turn: RunningTurn) -> RunningTurn {
        RunningTurn(threadID: turn.threadID, turnID: GatewayNotificationRouting.normalizeTurnID(turn.turnID))
    }

    func steer(_ submission: Submission, outgoing: ComposerDraftStore.OutgoingMessage?, activeTurn: TrackedTurn, context: String) {
        guard let host, !isClosed else { return }
        let key = Self.normalized(RunningTurn(threadID: activeTurn.threadID, turnID: activeTurn.turnID))
        let id = UUID()
        let stoppedAfterCompletion = stoppedTurns[key]?.completed == true
        if !stoppedAfterCompletion { inflightSteers[key, default: 0] += 1 }
        let feedback = host.feedbackForCurrentConversation()
        turns.beginSteer(threadID: activeTurn.threadID)
        tasks.start(id) { [self] in
            defer {
                turns.endSteer(threadID: activeTurn.threadID)
                if !stoppedAfterCompletion, let count = inflightSteers[key] {
                    inflightSteers[key] = count > 1 ? count - 1 : nil
                }
                continueStoppedTurn(key)
            }
            let session = await conversations.session(conversationID: submission.conversationID, threadID: activeTurn.threadID)
            @MainActor func recoverSteer(_ reason: String, targetEnded: Bool) async {
                feedback(.error)
                if targetEnded, stoppedTurns[key] == nil, !isClosed {
                    host.retireGatewayJob(threadID: activeTurn.threadID, turnID: activeTurn.turnID, jobID: activeTurn.jobID)
                }
                let messageID = submission.userMessageID
                guard await session.submissionFailed(messageID, failure: .rejected(reason)), let outgoing else { return }
                do {
                    try await drafts.restoreRejectedSteer(outgoing)
                    try await session.removeNotSent(messageID)
                } catch {
                    host.presentFailure(error.localizedDescription, conversationID: submission.conversationID)
                }
            }
            let ended = "The reply you were guiding ended, so this message wasn't sent."
            guard !stoppedAfterCompletion else {
                await recoverSteer(ended, targetEnded: true)
                return
            }
            let switched = host.switchedConversation(threadID: activeTurn.threadID) != nil
            do {
                try Task.checkCancellation()
                guard !isClosed else { throw CancellationError() }
                var additionalContext = submission.interactionMode.additionalContext
                additionalContext[SteerContext.additionalContextKey] = .init(kind: .application, value: context)
                if switched {
                    let receipt = try await submitToSwitchedChat(threadID: activeTurn.threadID, submission: submission,
                        ifActive: .steer, expectedRevision: nil, expectedTurnID: activeTurn.turnID,
                        additionalContext: additionalContext)
                    if case .notSent(let reason) = receipt.outcome,
                       receipt.steerTargetEnded || receipt.disposition == .wait {
                        await recoverSteer(reason, targetEnded: receipt.steerTargetEnded)
                    } else {
                        await settle(receipt, submission: submission, session: session, registersTurn: false)
                    }
                    return
                }
                let turnID = try await gateway.steerTurn(threadID: activeTurn.threadID, expectedTurnID: activeTurn.turnID,
                    clientUserMessageID: submission.userMessageID.uuidString, input: submission.input,
                    additionalContext: additionalContext)
                guard turnID == activeTurn.turnID else { throw GatewayClient.ClientError.invalidMessage }
                await session.accepted(submission.userMessageID, turnID: turnID)
            } catch {
                if !switched, case let .turnNotRunning(threadID, turnID) = (error as? GatewayRPCFailure)?.kind,
                   threadID == activeTurn.threadID, turnID == nil || turnID == activeTurn.turnID {
                    await recoverSteer(ended, targetEnded: true)
                } else {
                    if !(error is CancellationError) { feedback(.error) }
                    let failure = Self.inputDeliveryFailure(error)
                    await session.submissionFailed(submission.userMessageID, failure: failure)
                    if case .uncertain = failure { await host.reconcileInputDelivery(threadID: activeTurn.threadID) }
                }
            }
        }
    }

    func queue(messageID: UUID, conversationID: UUID, threadID: String, input: ConversationInput) {
        guard let host, !isClosed else { return }
        let feedback = host.feedbackForCurrentConversation()
        changeQueue(threadID: threadID) { [self] in
            let session = await conversations.session(conversationID: conversationID, threadID: threadID)
            do {
                let queued = try await gateway.queueMessage(threadID: threadID, clientUserMessageID: messageID.uuidString,
                    input: input)
                await session.queued(messageID, submission: queued)
            } catch is CancellationError {
                await session.submissionFailed(messageID, failure: .uncertain("Queueing was interrupted"))
            } catch {
                feedback(.error)
                let failure = Self.inputDeliveryFailure(error)
                await session.submissionFailed(messageID, failure: failure)
                if case .uncertain = failure { reconcileQueue(threadID: threadID) }
            }
        }
    }

    func reconcileQueue(threadID: String) {
        guard !isClosed else { return }
        queueReads.start(threadID) { [self] in
            guard await conversations.openThreadIDs().contains(threadID) else { return }
            let session = await conversations.session(threadID: threadID)
            guard await session.hasQueueReceipts(),
                  let supported = await host?.queueSupport(threadID: threadID), !isClosed else { return }
            let read = await session.beginQueueRead()
            guard supported else {
                await session.applyQueue(CodexAppServerV2.QueueListing(entries: [], hold: nil), read: read, threadIsIdle: true)
                return
            }
            do {
                let listing = try await gateway.queuedMessages(threadID: threadID)
                let activity = try await gateway.readActiveTurns()
                try Task.checkCancellation()
                guard !isClosed else { return }
                let idle = activity.canConfirmInactivity(for: threadID, switched: host?.switchedConversation(threadID: threadID))
                    && ConversationActivity(snapshot: activity, harnesses: host?.switchedConversation(threadID: threadID)
                        .map { [threadID: $0.coverageHarnesses] } ?? [:]).state(for: threadID) == .idle
                await session.applyQueue(listing, read: read, threadIsIdle: idle)
            } catch is CancellationError {
            } catch {
                logger.notice("queue read failed thread=\(threadID) error=\(error.localizedDescription)")
            }
        }
    }

    func startQueued(messageID: UUID, conversationID: UUID, threadID: String, settings: Settings) {
        startQueued(.receipt(messageID), conversationID: conversationID, threadID: threadID, settings: settings)
    }

    private func startQueued(_ selection: QueueSelection, conversationID: UUID, threadID: String, settings: Settings) {
        guard let host, !isClosed else { return }
        let feedback = host.feedbackForCurrentConversation()
        lock(conversationID: conversationID, sessionID: threadID)
        changeQueue(threadID: threadID) { [self] in
            defer { unlock(conversationID: conversationID, sessionID: threadID) }
            let session = await conversations.session(conversationID: conversationID, threadID: threadID)
            var selected: UUID?
            do {
                try Task.checkCancellation()
                guard !isClosed else { return }
                let queued: CodexAppServerV2.QueuedSubmission
                switch selection {
                case .receipt(let messageID):
                    guard let id = await session.queuedSubmissionID(for: messageID) else { return }
                    queued = CodexAppServerV2.QueuedSubmission(id: id, clientUserMessageId: messageID.uuidString)
                case .first:
                    guard let first = try await gateway.queuedMessages(threadID: threadID).entries.first else { return }
                    queued = first
                }
                selected = UUID(uuidString: queued.clientUserMessageId)
                try Task.checkCancellation()
                guard !isClosed else { return }
                try await gateway.verifyDispatchAllowed(to: threadID)
                try Task.checkCancellation()
                guard !isClosed else { return }
                if host.switchedConversation(threadID: threadID) == nil {
                    let thread = try await gateway.startOrResumeThread(threadID: threadID, model: settings.model.id,
                        cwd: settings.workingDirectory, serviceTier: settings.serviceTier,
                        provider: AgentProvider.provider(forThreadID: threadID))
                    await host.threadStarted(thread, session: session, settingsRevision: settings.selectionRevision,
                                             requestedServiceTier: settings.serviceTier, admittedSettings: nil)
                }
                try Task.checkCancellation()
                guard !isClosed else { return }
                let turnID = try await gateway.startQueuedMessage(threadID: threadID, queuedSubmissionID: queued.id)
                if !turns.hasCompleted(threadID: threadID, turnID: turnID) {
                    let jobID = GatewayNotificationRouting.jobID(threadID: threadID, turnID: turnID)
                    host.turnsChanged(turns.acceptDispatch(
                        ActiveJob(id: jobID, threadID: threadID),
                        turn: TrackedTurn(threadID: threadID, turnID: turnID, jobID: jobID),
                        conversationID: conversationID
                    ))
                    host.synchronizeConversationActivity()
                }
                if let selected { await session.accepted(selected, turnID: turnID) }
            } catch is CancellationError {
                reconcileQueue(threadID: threadID)
            } catch {
                feedback(.error)
                logger.error("queued start failed thread=\(threadID) error=\(error.localizedDescription)")
                await reportQueueFailure(error, messageID: selected, session: session, conversationID: conversationID)
                reconcileQueue(threadID: threadID)
            }
        }
    }

    func removeQueued(messageID: UUID, conversationID: UUID, threadID: String) {
        deleteQueued(messageID: messageID, conversationID: conversationID, threadID: threadID) { _ in }
    }

    func editQueued(messageID: UUID, conversationID: UUID, threadID: String,
                    content: ComposerDocumentContent, pins: [VisualPin], into draft: ComposerDraft) {
        deleteQueued(messageID: messageID, conversationID: conversationID, threadID: threadID) { [drafts] input in
            try await drafts.restoreMessage(content, input: input, pins: pins, to: draft)
        }
    }

    private func deleteQueued(messageID: UUID, conversationID: UUID, threadID: String,
                              keep: @escaping @MainActor (ConversationInput?) async throws -> Void) {
        guard let host, !isClosed else { return }
        let feedback = host.feedbackForCurrentConversation()
        changeQueue(threadID: threadID) { [self] in
            let session = await conversations.session(conversationID: conversationID, threadID: threadID)
            guard let queuedSubmissionID = await session.queuedSubmissionID(for: messageID) else { return }
            let input = await session.queuedInput(for: messageID)
            let deleted: Bool
            do {
                deleted = try await gateway.deleteQueuedMessage(threadID: threadID, queuedSubmissionID: queuedSubmissionID)
            } catch is CancellationError {
                reconcileQueue(threadID: threadID)
                return
            } catch {
                feedback(.error)
                await reportQueueFailure(error, messageID: messageID, session: session, conversationID: conversationID)
                reconcileQueue(threadID: threadID)
                return
            }
            guard deleted else {
                reconcileQueue(threadID: threadID)
                return
            }
            do {
                try await keep(input)
                await session.queueRemoved(messageID)
            } catch {
                feedback(.error)
                await session.queueEntryNotRestored(messageID,
                    reason: "Removed from the queue, but the draft could not keep it: \(error.localizedDescription)")
            }
        }
    }

    private func reportQueueFailure(_ error: Error, messageID: UUID?, session: ConversationSession, conversationID: UUID) async {
        if let messageID, await session.queueActionFailed(messageID, reason: error.localizedDescription) { return }
        host?.presentFailure(error.localizedDescription, conversationID: conversationID)
    }

    private func changeQueue(threadID: String, _ operation: @escaping @MainActor () async -> Void) {
        guard !isClosed else { return }
        let previous = queueChangeTails[threadID]
        let id = UUID()
        queueChangeTails[threadID] = id
        tasks.start(id) { [self] in
            if let previous { await tasks.value(previous) }
            await operation()
            if queueChangeTails[threadID] == id { queueChangeTails[threadID] = nil }
        }
    }

    func startTurn(_ submission: Submission, in target: ThreadTarget) {
        guard let host, !isClosed else { return }
        if let threadID = target.threadID, let header = host.switchedConversation(threadID: threadID) {
            startSwitchedTurn(submission, threadID: threadID, revision: header.revision)
            return
        }
        let sessionID = target.threadID
        let feedback = host.feedbackForCurrentConversation()
        let conversationID = submission.conversationID
        let userMessageID = submission.userMessageID
        let settings = submission.settings
        let started = ContinuousClock.now
        lock(conversationID: conversationID, sessionID: sessionID)

        tasks.start(UUID()) { [self] in
            var resolvedSessionID: String?
            var dispatchAttempted = false

            defer {
                unlock(conversationID: conversationID, sessionID: resolvedSessionID ?? sessionID)
            }

            do {
                try Task.checkCancellation()
                try await gateway.verifyDispatchAllowed(to: sessionID)
                try Task.checkCancellation()
                guard !isClosed else { return }
                // An existing or forked thread already belongs to a provider; only
                // a new one takes its provider from the selected model.
                let provider = switch target {
                case .existing(let threadID): AgentProvider.provider(forThreadID: threadID)
                case .fork(let point): AgentProvider.provider(forThreadID: point.threadID)
                case .start: settings.model.provider
                }
                let cwd = settings.workingDirectory
                // Claude runs the CLI in the working directory and has no
                // fallback the way Codex does, so an unset one must fail here
                // rather than as an opaque -32602 from the gateway.
                if provider == .claude, cwd?.isEmpty != false {
                    throw AgentProviderError.workingDirectoryRequired(provider)
                }
                if case .fork(let point) = target, settings.model.provider != provider,
                   host.switchedConversation(threadID: point.threadID) == nil {
                    throw AgentProviderError.forkRequiresProvider(provider)
                }

                guard !isClosed else { return }
                var thread: CodexAppServerV2.Thread
                if case .fork(let point) = target {
                    thread = try await gateway.forkThread(threadID: point.threadID, through: .turnEnd(point.lastTurnID),
                                                          serviceTier: settings.serviceTier).thread
                    if AgentProvider.provider(forThreadID: thread.id) == .claude { await metadata.sync() }
                } else {
                    thread = try await gateway.startOrResumeThread(
                        threadID: sessionID,
                        model: settings.model.id,
                        cwd: cwd,
                        serviceTier: settings.serviceTier,
                        provider: provider,
                        effort: settings.reasoning.effort?.rawValue
                    )
                }
                let settings = target == .start ? settings.admitted(to: thread, catalog: host.dispatchModelCatalog) : settings
                let threadID = thread.id
                guard !isClosed else { return }
                await drafts.bind(submission.draft, to: threadID)
                guard !isClosed else { return }

                let session = await conversations.session(conversationID: conversationID, threadID: threadID)
                resolvedSessionID = threadID
                if sessionID == nil {
                    host.turnsChanged(turns.lockThread(threadID))
                }
                let switched = thread.rcConversation.flatMap { $0.switched ? $0 : nil }
                var refusedChoice: (any Error)?
                if let switched {
                    do { thread.rcConversation = try await choose(settings, in: switched) } catch { refusedChoice = error }
                }
                await host.threadStarted(thread, session: session, settingsRevision: settings.selectionRevision,
                                         requestedServiceTier: settings.serviceTier,
                                         admittedSettings: sessionID == nil && refusedChoice == nil ? settings : nil)
                await sessionIndex.record(sessionID: threadID, conversationID: conversationID)
                guard !isClosed else { return }
                if let refusedChoice {
                    host.readHistory(ofCreatedThread: threadID)
                    throw refusedChoice
                }
                dispatchAttempted = true
                if switched != nil {
                    let receipt = try await submitToSwitchedChat(threadID: threadID, submission: submission, ifActive: .queue,
                        expectedRevision: thread.rcConversation?.revision, expectedTurnID: nil,
                        additionalContext: submission.interactionMode.additionalContext)
                    await settle(receipt, submission: submission, session: session, registersTurn: true)
                    host.readHistory(ofCreatedThread: threadID)
                    return
                }
                let turnID = try await gateway.startTurn(
                    threadID: threadID,
                    clientUserMessageID: userMessageID.uuidString,
                    input: submission.input,
                    model: settings.model.id,
                    cyberAccessProgram: settings.model.automaticCyberAccessProgram,
                    effort: settings.reasoning.effort?.rawValue,
                    cwd: cwd,
                    serviceTier: settings.serviceTier,
                    additionalContext: submission.interactionMode.additionalContext
                )

                if !turns.hasCompleted(threadID: threadID, turnID: turnID) {
                    let jobID = GatewayNotificationRouting.jobID(threadID: threadID, turnID: turnID)
                    host.turnsChanged(turns.acceptDispatch(
                        ActiveJob(id: jobID, threadID: threadID),
                        turn: TrackedTurn(threadID: threadID, turnID: turnID, jobID: jobID),
                        conversationID: conversationID
                    ))
                    host.synchronizeConversationActivity()
                }

                await session.accepted(userMessageID, turnID: turnID)
                readHistory(ofThreadCreatedBy: target, threadID: threadID, firstTurnID: turnID)
                logger.notice("turn accepted thread=\(threadID) new=\(sessionID == nil) elapsed=\(String(describing: started.duration(to: .now)))")
                if sessionID == nil, host.selectionIsCurrent(revision: settings.selectionRevision, threadID: threadID) {
                    await metadata.upsert(sessionID: threadID, modelID: settings.model.id,
                        reasoningSelectionID: settings.reasoning.id,
                        speed: settings.speedState.remembered,
                        source: .selection)
                }
            } catch is CancellationError {
                let session = await conversations.session(conversationID: conversationID, threadID: resolvedSessionID ?? sessionID)
                await session.submissionFailed(userMessageID, failure: dispatchAttempted ? .uncertain("Sending was interrupted") : .notDispatched)
            } catch {
                feedback(.error)
                let session = await conversations.session(conversationID: conversationID, threadID: resolvedSessionID ?? sessionID)
                let failure: ConversationState.SubmissionFailure = if GatewayClient.failedBeforeSending(error) { .notDispatched }
                    else if dispatchAttempted { Self.inputDeliveryFailure(error) } else { .rejected(error.localizedDescription) }
                await session.submissionFailed(userMessageID, failure: failure)
                if case .uncertain = failure, let threadID = resolvedSessionID {
                    await host.reconcileInputDelivery(threadID: threadID)
                    guard !isClosed, await session.deliveryIsUncertain(userMessageID) else { return }
                }
            }
        }
    }

    private func choose(_ settings: Settings, in header: ConversationSwitchHeader) async throws -> ConversationSwitchHeader {
        let update = ConversationSettingsUpdate(threadID: header.threadId, model: settings.model, reasoning: settings.reasoning,
                                                speedState: settings.speedState)
        let selection = ConversationSwitchHeader.Selection(update, model: settings.model, replacing: header.selection)
        guard selection != header.selection else { return header }
        let result = try await gateway.saveConversationSelection(ConversationSelectionSave(threadId: header.threadId,
            requestId: UUID().uuidString, expectedRevision: header.revision, selection: selection))
        guard result.status == .saved else { throw GatewayClient.ClientError.invalidMessage }
        return result.conversation
    }

    private func startSwitchedTurn(_ submission: Submission, threadID: String, revision: UInt64) {
        let conversationID = submission.conversationID
        lock(conversationID: conversationID, sessionID: threadID)
        tasks.start(UUID()) { [self] in
            defer { unlock(conversationID: conversationID, sessionID: threadID) }
            let session = await conversations.session(conversationID: conversationID, threadID: threadID)
            var dispatchAttempted = false
            do {
                try Task.checkCancellation()
                try await gateway.verifyDispatchAllowed(to: threadID)
                try Task.checkCancellation()
                guard !isClosed else { return }
                await drafts.bind(submission.draft, to: threadID)
                await sessionIndex.record(sessionID: threadID, conversationID: conversationID)
                guard !isClosed else { return }
                dispatchAttempted = true
                let receipt = try await submitToSwitchedChat(threadID: threadID, submission: submission, ifActive: .queue,
                    expectedRevision: revision, expectedTurnID: nil,
                    additionalContext: submission.interactionMode.additionalContext)
                await settle(receipt, submission: submission, session: session, registersTurn: true)
            } catch is CancellationError {
                await session.submissionFailed(submission.userMessageID,
                    failure: dispatchAttempted ? .uncertain("Sending was interrupted") : .notDispatched)
            } catch {
                host?.feedbackForCurrentConversation()(.error)
                let failure: ConversationState.SubmissionFailure = if GatewayClient.failedBeforeSending(error) { .notDispatched }
                    else if dispatchAttempted { Self.inputDeliveryFailure(error) } else { .rejected(error.localizedDescription) }
                await session.submissionFailed(submission.userMessageID, failure: failure)
                if case .uncertain = failure { await host?.reconcileInputDelivery(threadID: threadID) }
            }
        }
    }

    private func submitToSwitchedChat(
        threadID: String, submission: Submission, ifActive: ConversationInputSubmission.WhenActive,
        expectedRevision: UInt64?, expectedTurnID: String?,
        additionalContext: [String: CodexAppServerV2.AdditionalContextEntry]
    ) async throws -> ConversationInputReceipt {
        let inputID = submission.userMessageID.uuidString
        let deadline = ContinuousClock.now + Self.receiptReadWindow
        var receipt: ConversationInputReceipt?
        var unresolved: (any Error)?
        do {
            receipt = try await gateway.submitConversationInput(threadID: threadID, inputID: inputID,
                input: submission.input, ifActive: ifActive, expectedRevision: expectedRevision,
                expectedTurnID: expectedTurnID, additionalContext: additionalContext,
                cyberAccessProgram: expectedTurnID == nil ? submission.settings.model.automaticCyberAccessProgram : nil)
        } catch {
            guard case .uncertain = Self.inputDeliveryFailure(error) else { throw error }
            logger.notice("switched input thread=\(threadID) input=\(inputID) submit unresolved: \(error.localizedDescription)")
            unresolved = error
        }
        var delay = Duration.milliseconds(500)
        while receipt?.outcome ?? .pending == .pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: delay)
            try Task.checkCancellation()
            guard !isClosed else { throw CancellationError() }
            delay = min(delay * 2, .seconds(5))
            do {
                receipt = try await gateway.readConversationInput(threadID: threadID, inputID: inputID)
            } catch {
                logger.notice("switched input thread=\(threadID) input=\(inputID) read failed: \(error.localizedDescription)")
                guard Self.readIsRetryable(error) else { break }
            }
        }
        guard let receipt else { throw unresolved ?? GatewayClient.ClientError.requestTimedOut(method: "conversation/input/read") }
        if let expectedTurnID, let turnID = receipt.turnId, turnID != expectedTurnID {
            throw GatewayClient.ClientError.invalidMessage
        }
        logger.notice("switched input thread=\(threadID) input=\(inputID) disposition=\(String(describing: receipt.disposition))")
        return receipt
    }

    private static func readIsRetryable(_ error: any Error) -> Bool {
        if error is GatewayRPCFailure { return false }
        if case GatewayClient.ClientError.serverError = error { return false }
        return true
    }

    static let receiptReadWindow = Duration.seconds(120)

    private func settle(_ receipt: ConversationInputReceipt, submission: Submission, session: ConversationSession,
                        registersTurn: Bool) async {
        let messageID = submission.userMessageID
        switch receipt.outcome {
        case .startedTurn(let turnID), .steered(let turnID):
            if registersTurn, let host, !turns.hasCompleted(threadID: receipt.threadId, turnID: turnID) {
                let jobID = GatewayNotificationRouting.jobID(threadID: receipt.threadId, turnID: turnID)
                host.turnsChanged(turns.acceptDispatch(ActiveJob(id: jobID, threadID: receipt.threadId),
                    turn: TrackedTurn(threadID: receipt.threadId, turnID: turnID, jobID: jobID),
                    conversationID: submission.conversationID))
                host.synchronizeConversationActivity()
            }
            await session.accepted(messageID, turnID: turnID)
        case .notSent(let reason):
            host?.feedbackForCurrentConversation()(.error)
            await session.submissionFailed(messageID, failure: .rejected(reason))
            if receipt.disposition == .conflict { host?.switchSelectionConflicted(threadID: receipt.threadId) }
        case .pending:
            await session.submissionFailed(messageID, failure: .uncertain("The gateway hasn't confirmed this message yet."))
            await host?.reconcileInputDelivery(threadID: receipt.threadId)
        case .uncertain(let reason):
            await session.submissionFailed(messageID, failure: .uncertain(reason))
            await host?.reconcileInputDelivery(threadID: receipt.threadId)
        }
    }

    private func readHistory(ofThreadCreatedBy target: ThreadTarget, threadID: String, firstTurnID: String) {
        switch target {
        case .existing: return
        case .fork: host?.readHistory(ofCreatedThread: threadID)
        case .start:
            if turns.hasCompleted(threadID: threadID, turnID: firstTurnID) { host?.readHistory(ofCreatedThread: threadID) }
            else { historyAwaitingFirstTurns.insert(Self.normalized(RunningTurn(threadID: threadID, turnID: firstTurnID))) }
        }
    }

    private func lock(conversationID: UUID, sessionID: String?) {
        host?.turnsChanged(turns.lock(conversationID: conversationID, threadID: sessionID))
    }

    private func unlock(conversationID: UUID, sessionID: String?) {
        host?.turnsChanged(turns.unlock(conversationID: conversationID, threadID: sessionID))
    }

    private static func inputDeliveryFailure(_ error: Error) -> ConversationState.SubmissionFailure {
        if GatewayClient.failedBeforeSending(error) { return .notDispatched }
        if let failure = error as? GatewayRPCFailure {
            switch failure.kind {
            case .queueChangeUncertain, .inputDeliveryUncertain:
                return .uncertain(failure.localizedDescription)
            default:
                return .rejected(failure.localizedDescription)
            }
        }
        if case GatewayClient.ClientError.serverError = error { return .rejected(error.localizedDescription) }
        return .uncertain(error.localizedDescription)
    }

    private static func stopFailureMessage(_ error: Error) -> String {
        switch error {
        case let failure as GatewayRPCFailure:
            "Couldn't stop the agent: \(failure.message)"
        case GatewayClient.ClientError.serverError(let message, _):
            "Couldn't stop the agent: \(message)"
        case GatewayClient.ClientError.requestTimedOut:
            "The gateway didn't confirm the Stop, so the agent may still be running."
        case _ where GatewayClient.meansUnreachable(error):
            "Couldn't reach the gateway, so the agent may still be running."
        default:
            "Couldn't stop the agent: \(error.localizedDescription)"
        }
    }
}
