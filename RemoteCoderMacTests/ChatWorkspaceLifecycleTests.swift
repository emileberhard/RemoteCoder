import Foundation
import SQLite3
import SwiftUI
import Testing
import SpeechKit
@testable import RemoteCoder

@MainActor
struct ChatWorkspaceLifecycleTests {
    enum AdmissionTransition: CaseIterable { case inactive, pumpReplacement }

    @Test(arguments: AdmissionTransition.allCases)
    func lifecycleAdmissionUsesTheDeliveringPumpLifetime(_ transition: AdmissionTransition) async throws {
        let gateway = try FakeGatewayServer(threadID: "pump-lifetime")
        defer { await gateway.stop() }
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        let target = screen.target
        let thread = try fixture.thread("pump-lifetime", updatedAt: 1)
        await target.conversationList.record(thread)
        screen.setActiveSessionID(thread.id)
        let sink = AdmissionLifecycleSink(target: target)
        let pump = GatewayEventPump(gateway: target.gatewayClient, conversations: target.conversations, sink: sink)
        defer { for task in pump.stop() { await task.value } }
        pump.startIfNeeded()
        try #require(await waitUntil { sink.connected })
        _ = target.turns.adopt(threadID: thread.id, turnID: "turn")
        try #require(target.turns.busyThreadIDs.contains(thread.id))
        try #require(await target.conversations.existingSession(threadID: thread.id) == nil)

        let index = target.sessionIndex
        let entered = TestFlag()
        let release = DispatchSemaphore(value: 0)
        let heldIndex = Task.detached { await index.holdAdmissionLookup(entered: entered, release: release) }
        defer { release.signal(); _ = await heldIndex.value }
        try #require(await waitUntil { entered.value })
        try await gateway.notify("turn/completed", ["threadId": .string(thread.id),
            "turn": .object(["id": .string("turn"), "status": .string("completed"), "completedAt": .number(20)])])
        try #require(await waitUntil { sink.delivering })
        #expect(!sink.finished)
        var replacedTasks: [Task<Void, Never>] = []
        defer { for task in replacedTasks { await task.value } }
        switch transition {
        case .inactive:
            await target.handleScenePhaseInactive()
        case .pumpReplacement:
            replacedTasks = pump.stop()
            pump.startIfNeeded()
        }
        release.signal()
        #expect(await heldIndex.value)
        try #require(await waitUntil { sink.finished })
        #expect(target.acceptsWork)
        switch transition {
        case .inactive:
            #expect(!target.turns.busyThreadIDs.contains(thread.id))
            #expect(target.conversationList.header(id: thread.id)?.lastTurnCompletedAt == 20)
            let session = try #require(await target.conversations.existingSession(threadID: thread.id))
            #expect(await session.snapshot().lastTurnCompletedAt == 20)
        case .pumpReplacement:
            #expect(target.turns.busyThreadIDs.contains(thread.id))
            #expect(target.conversationList.header(id: thread.id)?.lastTurnCompletedAt == nil)
            #expect(await target.conversations.existingSession(threadID: thread.id) == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aSecondQuitJoinsAnExplicitRetirementRetryAfterKeepOpen() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let screen = try #require(workspace.screen(for: fixture.mini.id))
        try #require(await screen.prepareDraft())
        try #require(await screen.target.drafts.flush())
        let draft = try #require(await screen.target.drafts.draft(for: screen.newChatDestination))
        let recordingID = UUID()
        let directory = fixture.temporaryStorage.storage.directory(for: .target(hostID: fixture.mini.id)).appending(path: "drafts")
        let conflictingID = UUID()
        try await writeConflictingDraft(id: conflictingID, destination: draft.destination, directory: directory)
        screen.input = "Save this draft through the second quit"
        try await screen.target.drafts.appendDictation("and dictation", recordingID: recordingID, to: draft)
        var changed = fixture.mini
        changed.port = 3
        #expect(workspace.settings.upsert(changed))
        workspace.reconcileHosts()
        #expect(await workspace.finishHostChanges() == false)
        workspace.beginTermination()
        #expect(await workspace.flushForTermination().contains { $0.hasPrefix("Mac Mini: Drafts:") })
        #expect(screen.target.drafts.document(for: draft).content.expandedText == "Save this draft through the second quit and dictation")
        workspace.resumeAfterTermination()
        let failure = try #require(workspace.draftRetirementFailure(for: screen.executionTarget))
        #expect(!workspace.isRetryingDraftRetirement(failure.target))
        #expect(workspace.model(for: fixture.mini.id) == nil)
        try await writeConflictingDraft(id: conflictingID, destination: "thread:other-owner", directory: directory)

        workspace.retryDraftRetirement(failure.target)
        #expect(workspace.isRetryingDraftRetirement(failure.target))
        workspace.beginTermination()
        #expect(await workspace.flushForTermination().isEmpty)
        #expect(await workspace.finishHostChanges())
        #expect(workspace.draftRetirementFailure(for: failure.target) == nil)
        workspace.resumeAfterTermination()
        let replacement = try #require(workspace.model(for: fixture.mini.id))
        #expect(await replacement.drafts.draft(for: screen.newChatDestination)?.document?.content.expandedText == "Save this draft through the second quit and dictation")
        #expect(try await replacement.drafts.hasSavedReceipt(for: recordingID))
    }

    @Test(.timeLimit(.minutes(1))) func quitDuringSuccessfulRetirementJoinsItsDraftSaveWithoutReportingFailure() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let screen = try #require(workspace.screen(for: fixture.book.id))
        try #require(await screen.prepareDraft())
        screen.input = "Saved while retiring on quit"
        let directory = fixture.temporaryStorage.storage.directory(for: .target(hostID: fixture.book.id)).appending(path: "drafts")
        workspace.settings.delete(fixture.book)
        workspace.reconcileHosts()
        workspace.beginTermination()
        #expect(screen.target.isRetired)
        #expect(!workspace.models.contains { $0 === screen.target })

        #expect(await workspace.flushForTermination().isEmpty)
        #expect(await workspace.finishHostChanges())
        let cold = ComposerDraftStore(directory: directory)
        defer { await cold.retire() }
        #expect(await cold.draft(for: screen.newChatDestination)?.document?.content.expandedText == "Saved while retiring on quit")
    }

    enum PreDispatchStop: CaseIterable { case quit, cancellation }

    @Test func quitRejectsNewNotificationNavigationUntilKeepOpenResumes() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let book = try #require(workspace.screen(for: fixture.book.id))
        let thread = try fixture.thread("quit-notification", updatedAt: 1)
        await book.target.conversationList.record(thread)
        let payload = TaskCompletionNotificationPayload(eventID: "quit-notification", source: .codex, outcome: .success,
            conversationID: nil, sessionID: thread.id, hostID: fixture.book.id, promptPreview: "", messagePreview: "Done",
            workingDirectory: nil, createdAtUnixSeconds: 1_790_000_000)
        var dismissals = 0
        workspace.notificationSurfaces.register(id: UUID()) { dismissals += 1; return true }
        workspace.beginTermination()
        await workspace.handleCompletionNotificationTap(payload: payload)
        #expect(dismissals == 0)
        #expect(workspace.selectedHostID == fixture.mini.id)
        #expect(book.activeSessionID == nil)
        #expect(await workspace.flushForTermination().isEmpty)
        workspace.resumeAfterTermination()
        await workspace.handleCompletionNotificationTap(payload: payload)
        #expect(dismissals == 1)
    }

    @Test(arguments: PreDispatchStop.allCases)
    func stoppingBeforeTranscriptAdmissionRestoresTheDraft(_ stop: PreDispatchStop) async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try #require(fixture.workspace.selectedScreen)
        try #require(await screen.prepareDraft())
        screen.input = "Preserve the exact admitted message"
        let document = try #require(screen.composerDocument)
        let conversationID = screen.currentConversationID
        let sending = Task { await screen.send() }
        let stopped = TestFlag()
        withObservationTracking {
            _ = document.revision
        } onChange: {
            stopped.value = true
            switch stop {
            case .quit: MainActor.assumeIsolated { fixture.workspace.beginTermination() }
            case .cancellation: sending.cancel()
            }
        }
        #expect(await sending.value == false)
        #expect(stopped.value)
        let session = await screen.target.conversations.session(conversationID: conversationID, threadID: nil)
        let snapshot = await session.snapshot()
        #expect(snapshot.messages.isEmpty)
        #expect(screen.input == "Preserve the exact admitted message")
        #expect(await gateway.turnStarts.isEmpty)
        #expect(await gateway.steers.isEmpty)
        #expect(await gateway.requests("thread/queue/add").isEmpty)
        fixture.workspace.beginTermination()
        #expect(await fixture.workspace.flushForTermination().isEmpty)
        fixture.workspace.resumeAfterTermination()
        #expect(screen.target.acceptsWork)
        let resumed = await session.snapshot()
        #expect(resumed.messages.isEmpty)
        let reopened = ComposerDraftStore(directory: fixture.temporaryStorage.storage.directory(for: .host(fixture.mini.id)).appending(path: "drafts"))
        #expect(await reopened.draft(for: .newChat(screen.newChatDraftID))?.text == "Preserve the exact admitted message")
        #expect(await gateway.turnStarts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func keepOpenRearmsMetadataStatusObservationForLaterSyncFailures() async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try #require(fixture.workspace.selectedScreen)
        await fixture.workspace.bootstrap()
        await screen.target.prepareIfNeeded()
        await screen.target.metadataService.sync()
        #expect(screen.target.metadataStatus.error == nil)
        fixture.workspace.beginTermination()
        #expect(await fixture.workspace.flushForTermination().isEmpty)
        fixture.workspace.resumeAfterTermination()
        await screen.target.prepareIfNeeded()
        await gateway.stop()
        await screen.target.metadataService.sync()
        #expect(await waitUntil { screen.target.metadataStatus.error != nil })
    }

    @Test(.timeLimit(.minutes(1))) func quitClosesIntakeFlushesEveryHostAndKeepOpenRestoresDraftEditing() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let book = try #require(fixture.workspace.screen(for: fixture.book.id))
        try #require(await mini.prepareDraft())
        try #require(await book.prepareDraft())
        mini.input = "Mini admitted draft"
        book.input = "Book admitted draft"
        fixture.workspace.beginTermination()
        #expect(fixture.workspace.isQuiescing)
        #expect(!mini.target.acceptsWork && !book.target.acceptsWork)
        #expect(!mini.isRetired && !book.isRetired)
        mini.input = "Late mutation"
        #expect(mini.input == "Mini admitted draft")
        #expect(await mini.send() == false)
        let failures = await fixture.workspace.flushForTermination()
        #expect(failures.isEmpty)
        fixture.workspace.resumeAfterTermination()
        #expect(!fixture.workspace.isQuiescing)
        #expect(mini.target.acceptsWork && book.target.acceptsWork)
        mini.input = "Keep Open edit"
        #expect(mini.input == "Keep Open edit")
        fixture.workspace.beginTermination()
        #expect(await fixture.workspace.flushForTermination().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func quitReportsTheFailingHostsCheckpointAndKeepOpenAllowsRetry() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.screen(for: fixture.mini.id))
        try #require(await screen.prepareDraft())
        let session = await screen.target.conversations.session(threadID: "quit-checkpoint")
        _ = try await session.submit(ChatMessage(role: .user, text: "Previous local record"))
        try await session.flush()
        let directory = fixture.temporaryStorage.storage.directory(for: .device).appending(path: "conversations-v1/\(fixture.mini.id)")
        try await withCheckpointWriterLock(directory.appending(path: "\(session.conversationID).sqlite")) {
            await session.ingest(try GatewayEventFixture.item("item/started", item: .agentMessage(id: "answer", text: ""),
                threadID: "quit-checkpoint", turnID: "live", ordinal: 1, startedAtMs: 1, completedAtMs: 1), replay: false)
            await session.ingest(try GatewayEventFixture.delta("Unsaved tail", threadID: "quit-checkpoint", turnID: "live", itemID: "answer"), replay: false)
            fixture.workspace.beginTermination()
            let failures = await fixture.workspace.flushForTermination()
            #expect(failures.contains { $0.hasPrefix("Mac Mini: Conversation checkpoint") })
            #expect(!failures.contains { $0.hasPrefix("MacBook:") })
        }
        fixture.workspace.resumeAfterTermination()
        screen.input = "Normal edit after failure"
        #expect(screen.input == "Normal edit after failure")
        fixture.workspace.beginTermination()
        #expect(await fixture.workspace.flushForTermination().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func closingAScreenDuringDictationReleasesTheMicrophoneAndKeepsTheRecording() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = StubVoiceRecorder()
        let release = CaptureRelease()
        try #require(await screen.prepareDraft())
        let voice = VoiceInputController(access: .fixture, owner: screen.executionTarget, transcriber: StubTranscriber(text: "unused"),
                                         recorder: recorder, recordings: recordings.store, captureRelease: release, voices: recordings.voiceProfiles)
        screen.target.voice = voice
        await screen.micTapStart()

        screen.close()

        await release.wait()
        #expect(recorder.didStop && recorder.didDeactivate)
        try #require(await waitUntil { !voice.isTranscribing })
        #expect(try await voice.savedRecordings().count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func quittingDuringDictationKeepsTheAudioRecoverableWithoutTranscribingIt() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = StubVoiceRecorder()
        try #require(await screen.prepareDraft())
        screen.target.voice = VoiceInputController(access: .fixture, owner: screen.executionTarget,
            transcriber: StubTranscriber(text: "Do not silently discard audio"), recorder: recorder, recordings: recordings.store, voices: recordings.voiceProfiles)
        await screen.micTapStart()
        fixture.workspace.beginTermination()
        #expect(await fixture.workspace.flushForTermination().isEmpty)
        #expect(recorder.didStop && recorder.didDeactivate)
        let saved = try await screen.target.voice.savedRecordings()
        #expect(saved.count == 1)
        #expect(saved.first?.duration == .milliseconds(100))
        #expect(screen.input.isEmpty)
        fixture.workspace.resumeAfterTermination()
        #expect(await waitUntil { screen.recoverableDictations.count == 1 })
        screen.transcribeRecoverableDictation(try #require(saved.first?.id))
        #expect(await waitUntil { screen.input == "Do not silently discard audio" })
    }

    @Test(.timeLimit(.minutes(1))) func quitJoinsAHostRetirementAlreadyAdmittedAndReportsItsUnsavedCheckpoint() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.screen(for: fixture.book.id))
        let session = await screen.target.conversations.session(threadID: "retiring-checkpoint")
        _ = try await session.submit(ChatMessage(role: .user, text: "Previous local record"))
        try await session.flush()
        let directory = fixture.temporaryStorage.storage.directory(for: .device).appending(path: "conversations-v1/\(fixture.book.id)")
        try await withCheckpointWriterLock(directory.appending(path: "\(session.conversationID).sqlite")) {
            await session.ingest(try GatewayEventFixture.item("item/started", item: .agentMessage(id: "answer", text: ""),
                threadID: "retiring-checkpoint", turnID: "live", ordinal: 1, startedAtMs: 1, completedAtMs: 1), replay: false)
            await session.ingest(try GatewayEventFixture.delta("Unsaved retiring tail", threadID: "retiring-checkpoint", turnID: "live", itemID: "answer"), replay: false)
            fixture.workspace.settings.delete(fixture.book)
            fixture.workspace.reconcileHosts()
            fixture.workspace.beginTermination()
            #expect(screen.target.isRetired)
            #expect(!fixture.workspace.models.contains { $0 === screen.target })
            let failures = await fixture.workspace.flushForTermination()
            #expect(failures.contains { $0.hasPrefix("MacBook: Conversation checkpoint") })
            #expect(!failures.contains { $0.hasPrefix("Mac Mini:") })
        }
        fixture.workspace.resumeAfterTermination()
        #expect(screen.target.isRetired)
        #expect(fixture.workspace.selectedScreen?.target.acceptsWork == true)
    }

    @Test(arguments: WarmingBlocker.allCases)
    func speculativeHistoryIsBlockedForHiddenInactiveAndConstrainedHosts(_ blocker: WarmingBlocker) async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let model = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let normal = AppEnergyPolicy(isLowPowerModeEnabled: false, thermalState: .nominal)
        try #require(await waitUntil { model.target.shouldWarmConversations(policy: normal) },
                     "A visible, active host on an unmetered network warms conversations")
        var policy = normal
        switch blocker {
        case .lowPower: policy = AppEnergyPolicy(isLowPowerModeEnabled: true, thermalState: .nominal)
        case .seriousThermalState: policy = AppEnergyPolicy(isLowPowerModeEnabled: false, thermalState: .serious)
        case .hidden: model.setPresentation(TargetPresentation(presented: false))
        case .inactiveScene: await model.target.handleScenePhaseInactive()
        case .retired: model.target.beginRetirement()
        }
        #expect(!model.target.shouldWarmConversations(policy: policy))
    }

    @Test func removingAHostRetiresItsModelBeforeItLeavesTheRegistry() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let book = try #require(fixture.workspace.screen(for: fixture.book.id))

        fixture.workspace.settings.delete(fixture.book)
        fixture.workspace.reconcileHosts()

        // Synchronously, with no awaits in between: any suspended work inside the
        // model resumes to a retired object, never to a live one.
        #expect(book.isRetired)
        #expect(fixture.workspace.model(for: fixture.book.id) == nil)
        #expect(fixture.workspace.models.contains { $0 === book.target } == false)
        #expect(fixture.workspace.hasMultipleHosts == false)
        #expect(fixture.workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: fixture.workspace.keyWindow).hostStates.map(\.hostID) == [fixture.mini.id])
    }

    @Test(arguments: [false, true])
    func aHistoryInvalidationPendingAtRetirementNavigatesNothing(removed: Bool) async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))
        mini.setActiveSessionID("invalidated")
        let navigated = TestFlag()
        mini.target.onConversationNavigation = { navigated.value = true }

        await mini.target.apply(gatewayEvent: .historyInvalidated(threadID: "invalidated", removed: removed, sequence: nil))
        await mini.target.retire()

        #expect(!navigated.value)
        #expect(mini.activeSessionID == "invalidated")
    }

    @Test(.timeLimit(.minutes(1))) func aModelRetiredWhileBootstrapWasSuspendedStartsNothingNew() async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let finished = TestFlag()

        let prepare = Task { @MainActor in
            await mini.target.prepareIfNeeded()
            finished.value = true
        }
        await gateway.waitForRequest("initialize")

        fixture.workspace.settings.delete(fixture.mini)
        fixture.workspace.reconcileHosts()
        #expect(mini.isRetired)

        await prepare.value
        await mini.target.retire()
        #expect(finished.value)
        #expect(await mini.target.gatewayClient.isConnected == false)
        await #expect(throws: GatewayClient.ClientError.self) {
            try await mini.target.gatewayClient.connectIfNeeded()
        }
    }

    @Test(.timeLimit(.minutes(1))) func aReconfiguredHostsRetiredModelCannotPublishIntoItsReplacement() async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let original = try #require(fixture.workspace.screen(for: fixture.mini.id))
        #expect(await original.prepareDraft())
        original.input = "draft on the old address"

        var moved = fixture.mini
        moved.authToken = "rotated-token"
        fixture.workspace.settings.upsert(moved)
        fixture.workspace.reconcileHosts()

        await fixture.workspace.finishHostChanges()
        let replacement = try #require(fixture.workspace.screen(for: fixture.mini.id))
        #expect(replacement !== original)
        #expect(original.isRetired)
        #expect(original.target.isVisible == false)
        #expect(replacement.target.isVisible)

        // A send arriving after retirement never reaches the wire: no dispatch is
        // registered, no gateway error bubble appears, and nothing lands in the
        // replacement that now owns the address.
        let messagesBefore = original.messages.count
        original.input = "too late"
        #expect(await original.send() == false)
        #expect(original.messages.count == messagesBefore)
        #expect(original.target.turns.jobCount == 0)
        #expect(await gateway.requests("turn/start").isEmpty)
        #expect(replacement.messages.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func backgroundingCancelsAForegroundFanOutThatHasNotFinished() async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))

        let foreground = Task { await fixture.workspace.handleScenePhaseActive() }
        await gateway.waitForRequest("initialize")
        await fixture.workspace.handleScenePhaseBackground()
        await foreground.value

        #expect(await mini.target.gatewayClient.isConnected == false)
    }

    @Test(.timeLimit(.minutes(1))) func reactivatingDuringABackgroundPassLeavesEveryHostForeground() async throws {
        let gateway = try FakeGatewayServer()
        await gateway.serveVisuals()
        await gateway.holdRequest("visual/state/write")
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let book = try #require(fixture.workspace.screen(for: fixture.book.id))
        try #require(fixture.workspace.models.map(\.hostID) == [fixture.mini.id, fixture.book.id])
        fixture.workspace.select(hostID: fixture.book.id)
        let visual = VisualID(conversation: .init(hostID: fixture.mini.id, threadID: "thread"), title: "Plan")
        let save = try await mini.target.visualStates.stageSave("{}", for: visual, from: UUID())

        let background = Task { await fixture.workspace.handleScenePhaseBackground() }
        await gateway.waitForRequest("visual/state/write")
        await fixture.workspace.handleScenePhaseActive()
        await gateway.releaseRequest()
        await background.value

        #expect(try await save.value().json == "{}")
        #expect(mini.target.isSceneLive)
        #expect(book.target.isSceneLive)
    }

    @Test(.timeLimit(.minutes(1))) func aHiddenIdleHostStaysOffTheNetworkUntilItIsShown() async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(bookGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let book = try #require(fixture.workspace.screen(for: fixture.book.id))
        try #require(book.target.isVisible == false)
        let launchReads = await gateway.connectionCount

        await book.target.handleScenePhaseActive()
        #expect(await gateway.connectionCount == launchReads)

        fixture.workspace.select(hostID: fixture.book.id)
        await gateway.waitForRequest("initialize")
    }

    @Test func retirementJoinsCleanupEvenWhenTheWorkspaceAlreadyFencedTheModel() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let book = try #require(fixture.workspace.screen(for: fixture.book.id))
        fixture.workspace.settings.delete(fixture.book)
        fixture.workspace.reconcileHosts()
        async let first = book.target.retire()
        async let second = book.target.retire()
        let outcomes = await (first, second)
        #expect(outcomes.0)
        #expect(outcomes.1)
        await #expect(throws: HostDirectoriesError.self) {
            _ = try await book.target.directories.resolveHomePath()
        }
        await #expect(throws: GatewayClient.ClientError.self) {
            try await book.target.gatewayClient.connectIfNeeded()
        }
    }

    @Test(.timeLimit(.minutes(1))) func simultaneousSendsAdmitOnlyOneCopyOfAnUnchangedDraft() async throws {
        let gateway = try FakeGatewayServer()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        #expect(await model.prepareDraft())
        model.input = "Exactly one user message"
        async let first = model.send()
        async let second = model.send()
        let accepted = await [first, second]
        #expect(accepted.filter { $0 }.count == 1)
        #expect(model.messages.filter { $0.role == .user }.count == 1)
        await gateway.waitForRequest("turn/start")
        #expect(await gateway.turnStarts.map(\.text) == ["Exactly one user message"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func editingADraftWhileItsSendConnectsNeitherLosesNorRepeatsText(sendsAgain: Bool) async throws {
        let gateway = try FakeGatewayServer()
        await gateway.holdRequest("initialize")
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        try #require(await model.prepareDraft())
        model.input = "First"
        let first = Task { await model.send() }
        await gateway.waitForRequest("initialize")
        model.input = "First and more"
        let second = sendsAgain ? Task.immediate { await model.send() } : nil
        await gateway.releaseRequest()

        #expect(await first.value == false)
        guard let second else {
            #expect(model.input == "First and more")
            #expect(model.messages.isEmpty)
            return
        }
        #expect(await second.value)
        #expect(model.input.isEmpty)
        await gateway.waitForRequest("turn/start")
        #expect(await gateway.turnStarts.map(\.text) == ["First and more"])
        #expect(model.messages.filter { $0.role == .user }.map(\.text) == ["First and more"])
    }

    @Test func replacingAHostsModelInvalidatesTheViewsBoundToIt() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let original = try #require(fixture.workspace.selectedScreen)
        let invalidated = TestFlag()

        // Exactly what `ChatRootView.body` reads.
        withObservationTracking {
            _ = fixture.workspace.selectedModel
        } onChange: {
            invalidated.value = true
        }

        var moved = fixture.mini
        moved.hostname = "127.0.0.2"
        fixture.workspace.settings.upsert(moved)
        fixture.workspace.reconcileHosts()

        #expect(invalidated.value)
        await fixture.workspace.finishHostChanges()
        #expect(fixture.workspace.selectedScreen !== original)
        #expect(fixture.workspace.selectedModel?.host.hostname == "127.0.0.2")
        #expect(original.isRetired)
    }

    enum DictationHandOff: CaseIterable { case switchHost, call }

    @Test(.timeLimit(.minutes(1)), arguments: DictationHandOff.allCases, ["hands free note", ""])
    func dictationFinishesInItsOwnDraft(_ handOff: DictationHandOff, text: String) async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let mini = try #require(workspace.attachMainWindow().selectedScreen)
        let book = try #require(workspace.screen(for: fixture.book.id))
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = GatedVoiceRecorder(gate: .sessionRelease)
        defer { recorder.release() }
        let release = CaptureRelease()
        mini.target.voice = VoiceInputController(access: .fixture, owner: mini.executionTarget,
            transcriber: StubTranscriber(text: text), recorder: recorder,
            recordings: recordings.store, captureRelease: release, voices: recordings.voiceProfiles)
        try #require(await mini.prepareDraft())
        await mini.micTapStart()

        let handOffFinished = Task.immediate {
            switch handOff {
            case .switchHost:
                let panel = workspace.attachDraftWindow(slot: UUID())
                workspace.setWindowKey(panel)
                workspace.detachWindow(panel)
                #expect(mini.target.voice.isRecording)
                workspace.select(hostID: fixture.book.id)
                await release.wait()
            case .call:
                await release.handOffToCall()
            }
            return recorder.didDeactivate
        }

        // The microphone is released as the host leaves the screen, and the audio
        // it already captured lands in that host's own draft.
        try #require(!mini.target.voice.isRecording)
        try #require(await waitUntil { recorder.isHeld })
        recorder.release()
        #expect(await handOffFinished.value)
        if text.isEmpty {
            try #require(await waitUntil { mini.recoverableDictations.first?.status == .waiting })
            #expect(try await recordings.listedIDs() == Set(mini.recoverableDictations.map(\.id)))
            #expect(mini.input.isEmpty)
        } else {
            #expect(await waitUntil { mini.input == text })
            #expect(try await waitUntil { try await recordings.listedIDs().isEmpty })
        }
        #expect(recorder.didStop)
        #expect(book.input.isEmpty)
        #expect(mini.target.voice.isTranscribing == false)
    }

    @Test(arguments: ["manual", "newer-tap", "new-chat"])
    func aSuspendedNotificationCannotOverrideNewerNavigation(_ replacement: String) async throws {
        let gate = NotificationReadGate()
        let fixture = await WorkspaceFixture(loadConversationHeader: { owner, id in
            if id == "slow" { return await gate.read() }
            return try await owner.conversationHeader(threadID: id)
        })
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let mini = try #require(workspace.screen(for: fixture.mini.id))
        let book = try #require(workspace.screen(for: fixture.book.id))
        let slowThread = try fixture.thread("slow", updatedAt: 1)
        let newerThread = try fixture.thread("newer", updatedAt: 2)
        await mini.target.conversationList.record(newerThread)
        func notification(_ id: String, host: UUID) -> TaskCompletionNotificationPayload {
            TaskCompletionNotificationPayload(eventID: "question:" + id, source: .codex,
                outcome: nil, conversationID: nil, sessionID: id, hostID: host,
                promptPreview: "Question", messagePreview: "Choose", workingDirectory: nil,
                createdAtUnixSeconds: 1_790_000_000, questionItemID: "question-" + id)
        }
        let earlier = Task { await workspace.handleCompletionNotificationTap(payload: notification("slow", host: fixture.book.id)) }
        defer { gate.release(slowThread); earlier.cancel() }
        try #require(await waitUntil { gate.isWaiting })
        if replacement == "newer-tap" {
            await workspace.handleCompletionNotificationTap(payload: notification("newer", host: fixture.mini.id))
        } else {
            workspace.selectConversation(at: ConversationAddress(hostID: fixture.mini.id, threadID: "newer"))
            if replacement == "new-chat" { mini.startNewConversation() }
        }
        gate.release(slowThread)
        await earlier.value
        #expect(workspace.selectedHostID == fixture.mini.id)
        #expect(mini.activeSessionID == (replacement == "new-chat" ? nil : "newer"))
        #expect(book.activeSessionID == nil)
        #expect(book.questionFocusRequest == nil)
        if replacement == "newer-tap" { #expect(mini.questionFocusRequest?.itemID == "question-newer") }
    }

    @Suite(.serialized)
    @MainActor
    struct LaunchRestore {
        @Test func aRelaunchReopensTheConversationThatWasOpen() async throws {
            let fixture = await WorkspaceFixture()
            defer { await fixture.cleanUp() }
            let book = try #require(fixture.workspace.screen(for: fixture.book.id))
            await book.target.conversationList.record(try fixture.thread("open", updatedAt: 2))
            fixture.workspace.selectConversation(at: ConversationAddress(hostID: fixture.book.id, threadID: "open"))

            let relaunched = try await fixture.relaunch()
            await relaunched.bootstrap()
            #expect(await waitUntil { relaunched.selectedScreen?.activeSessionID == "open" })
            #expect(relaunched.selectedHostID == fixture.book.id)
        }

        @Test func aRelaunchShowsTheOpenConversationBeforeAnythingLoads() async throws {
            let fixture = await WorkspaceFixture()
            defer { await fixture.cleanUp() }
            let book = try #require(fixture.workspace.screen(for: fixture.book.id))
            await book.target.conversationList.record(try fixture.thread("open", updatedAt: 2))
            fixture.workspace.selectConversation(at: ConversationAddress(hostID: fixture.book.id, threadID: "open"))
            try #require(await waitUntil { fixture.workspace.selectedScreen?.activeSessionID == "open" })
            await fixture.workspace.handleScenePhaseInactive()

            let requested = TestFlag()
            let relaunched = try await fixture.relaunch { owner, id in
                requested.value = true
                return try await owner.conversationHeader(threadID: id)
            }
            let window = relaunched.attachMainWindow()
            #expect(window.selectedScreen?.activeSessionID == "open")
            #expect(relaunched.selectedHostID == fixture.book.id)
            #expect(!requested.value)
        }

        @Test func aRelaunchAfterStartingANewChatStaysOnTheNewChat() async throws {
            let fixture = await WorkspaceFixture()
            defer { await fixture.cleanUp() }
            let book = try #require(fixture.workspace.screen(for: fixture.book.id))
            await book.target.conversationList.record(try fixture.thread("open", updatedAt: 2))
            fixture.workspace.selectConversation(at: ConversationAddress(hostID: fixture.book.id, threadID: "open"))
            book.startNewConversation()

            let draft = book.newChatDraftID
            let relaunched = try await fixture.relaunch { owner, id in
                Issue.record("New chat requested a conversation header")
                return try await owner.conversationHeader(threadID: id)
            }
            let screen = try #require(relaunched.attachMainWindow().selectedScreen)
            #expect(relaunched.selectedHostID == fixture.book.id)
            #expect(screen.activeSessionID == nil)
            #expect(screen.newChatDraftID == draft)
        }

        @Test func aRelaunchReopensTheUnsentDraftThatWasOnScreen() async throws {
            let fixture = await WorkspaceFixture()
            defer { await fixture.cleanUp() }
            fixture.workspace.select(hostID: fixture.book.id)
            let book = try #require(fixture.workspace.screen(for: fixture.book.id))
            try #require(await book.prepareDraft())
            book.input = "Half-dictated plan"
            book.startNewConversation()
            let second = book.newChatDraftID
            try #require(await book.prepareDraft())
            book.input = "Another idea"
            book.selectModel(try CodexModelFixtures.option(CodexModelFixtures.astraID), for: nil)
            book.selectReasoning(.effort(.high), for: nil)
            NewChatDefaults.recordReasoningSelection(.effort(.low), defaults: book.target.chatDefaults)

            let relaunched = try await fixture.relaunch()
            let screen = try #require(relaunched.attachMainWindow().selectedScreen)
            #expect(relaunched.selectedHostID == fixture.book.id)
            #expect(screen.newChatDraftID == second)
            #expect(await screen.prepareDraft())
            #expect(screen.input == "Another idea")
            #expect(screen.reasoningSelection == .effort(.high))
            #expect(screen.currentDraft?.newChat?.modelID == CodexModelFixtures.astraID)
            #expect(await waitUntil { screen.target.drafts.unsentDrafts.map(\.title).sorted() == ["Another idea", "Half-dictated plan"] })
        }

        @Test func aNotificationThatLaunchedTheAppWinsOverTheConversationThatWasOpen() async throws {
            let fixture = await WorkspaceFixture()
            defer { await fixture.cleanUp() }
            let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))
            let book = try #require(fixture.workspace.screen(for: fixture.book.id))
            await mini.target.conversationList.record(try fixture.thread("tapped", updatedAt: 1))
            await book.target.conversationList.record(try fixture.thread("open", updatedAt: 2))
            fixture.workspace.selectConversation(at: ConversationAddress(hostID: fixture.book.id, threadID: "open"))
            let relaunched = try await fixture.relaunch()
            let screenID = UUID()
            relaunched.events.register(id: screenID) { event in
                guard case .completionNotificationTap(let payloadJSON) = event else { return }
                Task { await relaunched.handleCompletionNotificationTap(payloadJSON: payloadJSON) }
            }
            relaunched.events.setActive(true, screen: screenID)
            relaunched.events.receive(.completionNotificationTap(
                payloadJSON: try String(decoding: JSONEncoder().encode(notification("tapped", host: fixture.mini.id)), as: UTF8.self)))
            await relaunched.bootstrap()
            try #require(await waitUntil { relaunched.screen(for: fixture.mini.id)?.activeSessionID == "tapped" })
            #expect(relaunched.selectedHostID == fixture.mini.id)
            #expect(relaunched.screen(for: fixture.mini.id)?.activeSessionID == "tapped")
            #expect(relaunched.screen(for: fixture.book.id)?.activeSessionID == nil)
        }

        @Test func navigatingBeforeTheRestoredHeaderArrivesKeepsTheNewerChoice() async throws {
            let fixture = await WorkspaceFixture()
            defer { await fixture.cleanUp() }
            let book = try #require(fixture.workspace.screen(for: fixture.book.id))
            let open = try fixture.thread("open", updatedAt: 2)
            await book.target.conversationList.record(open)
            fixture.workspace.selectConversation(at: ConversationAddress(hostID: fixture.book.id, threadID: "open"))

            let gate = NotificationReadGate()
            let returned = TestFlag()
            let relaunched = try await fixture.relaunch { owner, id in
                guard id == "open" else { return try await owner.conversationHeader(threadID: id) }
                let thread = await gate.read()
                returned.value = true
                return thread
            }
            defer { gate.release(open) }
            _ = relaunched.attachMainWindow()
            try #require(await waitUntil { gate.isWaiting })
            let mini = try #require(relaunched.screen(for: fixture.mini.id))
            await mini.target.conversationList.record(try fixture.thread("newer", updatedAt: 3))
            relaunched.selectConversation(at: ConversationAddress(hostID: fixture.mini.id, threadID: "newer"))
            gate.release(open)
            #expect(await waitUntil { returned.value })
            #expect(relaunched.selectedHostID == fixture.mini.id)
            #expect(mini.activeSessionID == "newer")
            #expect(relaunched.screen(for: fixture.book.id)?.activeSessionID == nil)
        }

        private func notification(_ sessionID: String, host: UUID) -> TaskCompletionNotificationPayload {
            TaskCompletionNotificationPayload(eventID: "completion:" + sessionID, source: .codex,
                outcome: nil, conversationID: nil, sessionID: sessionID, hostID: host,
                promptPreview: "Prompt", messagePreview: "Done", workingDirectory: nil,
                createdAtUnixSeconds: 1_790_000_000, questionItemID: nil)
        }
    }

    @Test func aRefusedCoverKeepsTheNotificationRetryableWithoutChangingSelection() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let book = try #require(workspace.screen(for: fixture.book.id))
        let thread = try fixture.thread("covered-target", updatedAt: 1)
        await book.target.conversationList.record(thread)
        let payload = TaskCompletionNotificationPayload(eventID: "covered", source: .codex, outcome: .success,
            conversationID: nil, sessionID: thread.id, hostID: fixture.book.id, promptPreview: "", messagePreview: "Done",
            workingDirectory: nil, createdAtUnixSeconds: 1_790_000_000)
        let surface = UUID()
        workspace.notificationSurfaces.register(id: surface) { false }
        await workspace.handleCompletionNotificationTap(payload: payload)
        #expect(workspace.selectedHostID == fixture.mini.id)
        #expect(book.activeSessionID == nil)
        #expect(workspace.notifications.banner?.payload == payload)
        #expect(workspace.notifications.banner?.delivery.title == "Couldn't open notification")
        workspace.notificationSurfaces.register(id: surface) { true }
        await workspace.handleCompletionNotificationTap(payload: payload)
        #expect(workspace.selectedHostID == fixture.book.id)
        #expect(book.activeSessionID == thread.id)
    }

    @Test(arguments: ["inactive", "background", "reactivated"])
    func aLateCoverRefusalCannotRecreateAnAlertAfterInactivity(_ transition: String) async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let book = try #require(workspace.screen(for: fixture.book.id))
        let payload = TaskCompletionNotificationPayload(eventID: "pending-cover", source: .codex, outcome: nil,
            conversationID: nil, sessionID: "question-target", hostID: fixture.book.id, promptPreview: "", messagePreview: "Choose",
            workingDirectory: nil, createdAtUnixSeconds: 1_790_000_000, questionItemID: "question")
        var dismissal: CheckedContinuation<Bool, Never>?
        workspace.notificationSurfaces.register(id: UUID()) {
            await withCheckedContinuation { dismissal = $0 }
        }
        let navigation = Task { await workspace.handleCompletionNotificationTap(payload: payload) }
        defer { dismissal?.resume(returning: false); navigation.cancel() }
        try #require(await waitUntil { dismissal != nil })
        if transition == "background" { await workspace.handleScenePhaseBackground() }
        else { await workspace.handleScenePhaseInactive() }
        if transition == "reactivated" { await workspace.handleScenePhaseActive() }
        dismissal?.resume(returning: false)
        dismissal = nil
        await navigation.value
        #expect(workspace.notifications.banner == nil)
        #expect(workspace.selectedHostID == fixture.mini.id)
        #expect(book.activeSessionID == nil)
        #expect(book.questionFocusRequest == nil)
    }

    @Test(arguments: [true, false])
    func anExplicitSystemTapStartingInactiveRoutesOnlyAfterSuccessfulDismissal(_ dismissed: Bool) async throws {
        let fixture = await WorkspaceFixture(notificationApplicationIsActive: { false })
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let book = try #require(workspace.screen(for: fixture.book.id))
        let thread = try fixture.thread("system-tap", updatedAt: 1)
        await book.target.conversationList.record(thread)
        await workspace.handleScenePhaseInactive()
        workspace.notificationSurfaces.register(id: UUID()) { dismissed }
        let payload = TaskCompletionNotificationPayload(eventID: "system-tap", source: .codex, outcome: nil,
            conversationID: nil, sessionID: thread.id, hostID: fixture.book.id, promptPreview: "", messagePreview: "Choose",
            workingDirectory: nil, createdAtUnixSeconds: 1_790_000_000, questionItemID: "question")
        await workspace.handleCompletionNotificationTap(payload: payload)
        #expect(workspace.selectedHostID == (dismissed ? fixture.book.id : fixture.mini.id))
        #expect(book.activeSessionID == (dismissed ? thread.id : nil))
        #expect(book.questionFocusRequest?.itemID == (dismissed ? "question" : nil))
        #expect(workspace.notifications.banner == nil)
    }

    @Test func onlyACompletionOnScreenWithTheDrawerClosedIsSeen() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let mini = try #require(workspace.screen(for: fixture.mini.id))
        let book = try #require(workspace.screen(for: fixture.book.id))
        for (model, threadID) in [(mini, "mini-thread"), (book, "book-thread")] {
            let thread = try fixture.thread(threadID, updatedAt: 1)
            await model.target.conversationList.record(thread)
            model.resumeConversation(thread)
        }
        let later = Int64(Date.now.timeIntervalSince1970) + 1_000
        func isUnread(_ model: ChatScreenModel) throws -> Bool {
            model.target.conversationList.marks.isUnread(try #require(model.target.conversationList.threads.first))
        }
        try await finish(mini, "mini-thread", at: later)
        #expect(await waitUntil { (try? isUnread(mini)) == false })
        await mini.target.conversationList.recordTurnCompletion(threadID: "mini-thread", completedAt: later + 1)
        #expect(try isUnread(mini))

        try await finish(book, "book-thread", at: later)
        #expect(try isUnread(book))
        workspace.setHistoryDrawerOpen(true, overlaysTranscript: true, in: workspace.keyWindow)
        workspace.select(hostID: fixture.book.id)
        #expect(try isUnread(book))
        workspace.setHistoryDrawerOpen(false, overlaysTranscript: true, in: workspace.keyWindow)
        #expect(await waitUntil { (try? isUnread(book)) == false })

        await workspace.handleScenePhaseBackground()
        try await finish(book, "book-thread", at: later + 2)
        #expect(await waitUntil { book.target.conversationList.threads.first?.lastTurnCompletedAt == later + 2 })
        #expect(try isUnread(book))
        await workspace.handleScenePhaseActive()
        #expect(await waitUntil { (try? isUnread(book)) == false })
        #expect(try isUnread(mini))
    }

    @Test(arguments: [true, false])
    func anOpenHistoryPanelMarksOnlyAnUnobscuredTranscriptSeen(_ overlaysTranscript: Bool) async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let screen = try #require(workspace.screen(for: fixture.mini.id))
        let thread = try fixture.thread("sidebar-thread", updatedAt: 1)
        await screen.target.conversationList.record(thread)
        screen.resumeConversation(thread)
        workspace.setHistoryDrawerOpen(true, overlaysTranscript: overlaysTranscript, in: workspace.keyWindow)

        let completedAt = Int64(Date.now.timeIntervalSince1970) + 1_000
        try await finish(screen, thread.id, at: completedAt)
        let session = try #require(screen.selectedConversation)
        await screen.publish(await session.snapshot())
        func isUnread() throws -> Bool {
            screen.target.conversationList.marks.isUnread(try #require(screen.target.conversationList.threads.first))
        }
        #expect(try isUnread() == overlaysTranscript)

        // A newer sidebar header is not evidence that its reply was presented.
        await screen.target.conversationList.recordTurnCompletion(threadID: thread.id, completedAt: completedAt + 1)
        screen.publishSeenCompletion()
        #expect(try isUnread())
    }

    @Test func aClaudeReplyFinishedOnScreenStaysSeenWhenItsTranscriptTimeArrives() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let mini = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let thread = try fixture.thread("claude_thread", updatedAt: 1)
        await mini.target.conversationList.record(thread)
        mini.resumeConversation(thread)

        let received = Int64(Date.now.timeIntervalSince1970) + 1_000
        try await finish(mini, "claude_thread", at: received)
        #expect(await waitUntil { mini.target.conversationList.marks.threads["claude_thread"]?.seenThrough == received })
        await mini.target.conversationList.recordTurnCompletion(threadID: "claude_thread", completedAt: received - 1)
        let row = try #require(mini.target.conversationList.threads.first)
        #expect(row.lastTurnCompletedAt == received - 1)
        #expect(mini.target.conversationList.marks.isUnread(row) == false)
    }

    @Test func aNotificationTapOpensItsConversationBeforeRevealingTheHost() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let book = try #require(workspace.screen(for: fixture.book.id))
        let previous = try fixture.thread("book-previous", updatedAt: 1)
        await book.target.conversationList.record(previous)
        await book.target.conversationList.record(try fixture.thread("book-tapped", updatedAt: 2))
        book.resumeConversation(previous)
        func isPreviousUnread() throws -> Bool {
            book.target.conversationList.marks.isUnread(try #require(book.target.conversationList.threads.first { $0.id == "book-previous" }))
        }

        let later = Int64(Date.now.timeIntervalSince1970) + 1_000
        try await finish(book, "book-previous", at: later)
        #expect(await waitUntil { (try? isPreviousUnread()) == true })
        let payload = TaskCompletionNotificationPayload(
            eventID: "event-1", source: .codex, outcome: .success, conversationID: nil,
            sessionID: "book-tapped", hostID: fixture.book.id, promptPreview: "Prompt", messagePreview: "Done",
            workingDirectory: nil, createdAtUnixSeconds: TimeInterval(later)
        )
        await workspace.handleCompletionNotificationTap(payloadJSON: try String(decoding: JSONEncoder().encode(payload), as: UTF8.self))
        #expect(workspace.selectedScreen === book)
        #expect(book.activeSessionID == "book-tapped")
        #expect(try isPreviousUnread())

        book.resumeConversation(previous)
        #expect(await waitUntil { (try? isPreviousUnread()) == false })
    }

    private func finish(_ model: ChatScreenModel, _ threadID: String, at completedAt: Int64) async throws {
        await model.target.apply(gatewayEvent: try #require(GatewayNotificationRouting.route(GatewayEventFixture.notification(
            method: "turn/completed",
            params: .object(["threadId": .string(threadID), "turn": .object([
                "id": .string("turn-\(completedAt)"), "status": .string("completed"), "completedAt": .number(Double(completedAt)),
            ])]),
            receivedAt: .now, sequence: nil))))
    }
}

@MainActor
struct AppSceneLifecycleTests {
    @Test func aggregateChangesOnlyWhenTheAppAsAWholeChanges() {
        let scenes = ScenePhaseAggregate()
        let first = UUID()
        let second = UUID()

        #expect(scenes.update(.active, scene: first) == .active)
        #expect(scenes.update(.active, scene: second) == nil)
        #expect(scenes.update(.background, scene: first) == nil)
        #expect(scenes.isActive)
        #expect(scenes.update(.background, scene: second) == .background)
        #expect(scenes.update(.background, scene: second) == nil)
        #expect(!scenes.isActive)
    }

    @Test func aClosedSceneStopsCountingAndTheLastOneNeverEndsTheApp() {
        let scenes = ScenePhaseAggregate()
        let first = UUID()
        let second = UUID()
        _ = scenes.update(.active, scene: first)
        _ = scenes.update(.background, scene: second)

        #expect(scenes.remove(scene: first) == .background)
        #expect(scenes.remove(scene: second) == nil)
        #expect(scenes.remove(scene: UUID()) == nil)
    }

    @Test func oneBackgroundedSceneKeepsTheWorkspaceForegroundUntilTheOtherLeavesToo() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let app = RemoteCoderAppModel(workspace: fixture.workspace, voiceCalls: TestVoiceCalls.center, scenes: ScenePhaseAggregate(),
                                      makeBackgroundExecution: { StubBackgroundExecution() })
        let model = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let normal = AppEnergyPolicy(isLowPowerModeEnabled: false, thermalState: .nominal)
        let first = UUID()
        let second = UUID()

        await app.apply(.active, scene: first)
        await app.apply(.active, scene: second)
        try #require(await waitUntil { model.target.shouldWarmConversations(policy: normal) })

        await app.apply(.background, scene: first)
        #expect(model.target.shouldWarmConversations(policy: normal))
        #expect(app.isApplicationActive)

        await app.apply(.background, scene: second)
        #expect(!model.target.shouldWarmConversations(policy: normal))
        #expect(!app.isApplicationActive)
    }

    @Test func activatingTheAppReconcilesTheCurrentHosts() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let app = RemoteCoderAppModel(workspace: fixture.workspace, voiceCalls: TestVoiceCalls.center, scenes: ScenePhaseAggregate(),
                                      makeBackgroundExecution: { StubBackgroundExecution() })
        let book = try #require(fixture.workspace.screen(for: fixture.book.id))

        fixture.workspace.settings.delete(fixture.book)
        #expect(!book.isRetired)

        await app.apply(.active, scene: UUID())

        #expect(book.isRetired)
    }
}

@MainActor
private func withCheckpointWriterLock(_ file: URL, operation: () async throws -> Void) async throws {
    var opened: OpaquePointer?
    let result = sqlite3_open_v2(file.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
    guard result == SQLITE_OK, let opened else {
        let detail = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the checkpoint writer fixture."
        if let opened { sqlite3_close(opened) }
        throw CheckpointDatabase.Failure(operation: "open competing writer", code: result, detail: detail)
    }
    defer { sqlite3_close(opened) }
    let locked = sqlite3_exec(opened, "BEGIN IMMEDIATE", nil, nil, nil)
    guard locked == SQLITE_OK else {
        throw CheckpointDatabase.Failure(operation: "lock competing writer", code: locked, detail: String(cString: sqlite3_errmsg(opened)))
    }
    defer { sqlite3_exec(opened, "ROLLBACK", nil, nil, nil) }
    try await operation()
}

@MainActor
private final class NotificationReadGate {
    private var continuation: CheckedContinuation<ConversationHeader, Never>?
    var isWaiting: Bool { continuation != nil }

    func read() async -> ConversationHeader {
        await withCheckedContinuation { continuation = $0 }
    }

    func release(_ thread: ConversationHeader) {
        continuation?.resume(returning: thread)
        continuation = nil
    }
}

enum WarmingBlocker: CaseIterable, Sendable {
    case lowPower, seriousThermalState, hidden, inactiveScene, retired
}

fileprivate extension ConversationIndex {
    func holdAdmissionLookup(entered: TestFlag, release: DispatchSemaphore) -> Bool {
        entered.value = true
        return release.wait(timeout: .now() + 10) == .success
    }
}

@MainActor
private final class AdmissionLifecycleSink: GatewayEventSink {
    private let target: ChatTargetModel
    private(set) var connected = false
    private(set) var delivering = false
    private(set) var finished = false

    init(target: ChatTargetModel) { self.target = target }

    var isRetired: Bool { target.isRetired }
    var acceptsGatewayEvents: Bool { target.acceptsGatewayEvents }
    var acceptsConnectionReports: Bool { true }

    func apply(gatewayEvent event: RoutedGatewayEvent, replay: Bool) async {
        guard case .turnEvent = event else { return await target.apply(gatewayEvent: event, replay: replay) }
        delivering = true
        await target.apply(gatewayEvent: event, replay: replay)
        finished = true
    }

    func gatewayConnectionChanged(_ link: GatewayEventPump.Link, connection: UUID?) { connected = link == .connected }
    func gatewayConnectivityChanged(_ connectivity: GatewayConnectivity) {}
    func gatewayNetworkPathChanged() {}
    func gatewayActivityRefreshRequested() {}
    func gatewayThreadClosed(_ threadID: String, receipt: GatewayWireReceipt?) {}
    func gatewayQuestionsChanged(_ change: ServerNotification.QuestionsChanged) {}
    func defersReplay(_ event: RoutedGatewayEvent) -> Bool { false }
    func reconcile(gap: ReplayProgress.Gap) async {}
}
