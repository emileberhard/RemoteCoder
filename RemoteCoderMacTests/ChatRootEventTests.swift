import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct ChatRootEventTests {
    enum Supersession: Sendable { case cancellation, navigation }

    @Test
    func navigationAfterPreparationWinsBeforeOpeningConsumption() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let window = workspace.attachMainWindow()
        defer { workspace.detachWindow(window) }
        let mini = try #require(workspace.model(for: fixture.mini.id))
        let book = try #require(window.screen(for: .init(hostID: fixture.book.id)))
        book.activeConversation = try fixture.thread("book-open", updatedAt: 20)
        let address = ConversationAddress(hostID: fixture.book.id, threadID: "book-open")
        window.removeScreen(for: mini.target)
        let generation = workspace.navigationGeneration
        let event = ExternalEvent.quickAction(.init(action: .newChat))
        try await workspace.prepareWindowForExternalEvent(event, in: window, admittedGeneration: generation)
        let prepared = ChatOpeningEvent(event: event, generation: generation)

        workspace.selectConversation(at: address)
        var performed = false
        prepared.performIfCurrent(in: window, navigationGeneration: workspace.navigationGeneration) { _ in
            performed = true
            _ = workspace.startNewConversation(onHostID: mini.hostID)
        }

        #expect(!performed)
        #expect(workspace.isShowingConversation(at: address, on: window.selectedScreen))
    }

    @Test
    func notificationAndDeferredSwitchCommitIntoMainWindowEvenWhenQuickEntryTakesFocus() async throws {
        var headerContinuation: CheckedContinuation<ConversationHeader, Error>?
        var headerReadStarted = false
        let fixture = await WorkspaceFixture(loadConversationHeader: { _, _ in
            try await withCheckedThrowingContinuation { continuation in
                headerReadStarted = true
                headerContinuation = continuation
            }
        })
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let main = workspace.attachMainWindow()
        defer { workspace.detachWindow(main) }
        let mainMini = try #require(main.screen(for: .init(hostID: fixture.mini.id)))
        let chatA = try fixture.thread("chat-a", updatedAt: 10)
        let chatB = try fixture.thread("chat-b", updatedAt: 20)
        let chatC = try fixture.thread("chat-c", updatedAt: 30)
        mainMini.activeConversation = chatA
        await mainMini.target.conversationList.record(chatC)

        let notificationTask = Task {
            await workspace.handleCompletionNotificationTap(
                payload: TaskCompletionNotificationPayload(
                    eventID: "completion:chat-b",
                    source: .codex,
                    outcome: nil,
                    conversationID: nil,
                    sessionID: "chat-b",
                    hostID: fixture.mini.id,
                    promptPreview: "Done",
                    messagePreview: "Ready",
                    workingDirectory: nil,
                    createdAtUnixSeconds: 1_790_000_000,
                    questionItemID: nil
                ),
                in: main
            )
        }
        try #require(await waitUntil { headerReadStarted })

        let quickEntry = workspace.attachDraftWindow(slot: UUID())
        defer { workspace.detachWindow(quickEntry) }
        let quickEntryScreen = try #require(quickEntry.selectedScreen)
        try #require(await quickEntryScreen.prepareDraft())
        quickEntryScreen.input = "QuickEntry draft"
        workspace.setWindowKey(quickEntry)
        #expect(workspace.keyWindow === quickEntry)

        headerContinuation?.resume(returning: chatB)
        await notificationTask.value

        #expect(workspace.isShowingConversation(at: ConversationAddress(hostID: fixture.mini.id, threadID: "chat-b"),
                                                on: main.selectedScreen))
        #expect(quickEntry.selectedScreen?.activeSessionID == nil)
        #expect(quickEntryScreen.input == "QuickEntry draft")

        let addressC = ConversationAddress(hostID: fixture.mini.id, threadID: "chat-c")
        #expect(workspace.switchConversation(to: addressC, in: main) == .changed)
        #expect(await waitUntil { workspace.isShowingConversation(at: addressC, on: main.selectedScreen) })
        #expect(quickEntry.selectedScreen?.activeSessionID == nil)
        #expect(quickEntryScreen.input == "QuickEntry draft")
    }

    @Test
    func closingAndReopeningMainWindowCancelsPendingNotificationCommit() async throws {
        var headerContinuation: CheckedContinuation<ConversationHeader, Error>?
        var headerReadStarted = false
        let fixture = await WorkspaceFixture(loadConversationHeader: { _, _ in
            try await withCheckedThrowingContinuation { continuation in
                headerReadStarted = true
                headerContinuation = continuation
            }
        })
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let main = workspace.attachMainWindow()
        defer { workspace.detachWindow(main) }
        let mainMini = try #require(main.screen(for: .init(hostID: fixture.mini.id)))
        let chatA = try fixture.thread("chat-a", updatedAt: 10)
        let chatB = try fixture.thread("chat-b", updatedAt: 20)
        mainMini.activeConversation = chatA

        let notificationTask = Task {
            await workspace.handleCompletionNotificationTap(
                payload: TaskCompletionNotificationPayload(
                    eventID: "completion:chat-b",
                    source: .codex,
                    outcome: nil,
                    conversationID: nil,
                    sessionID: "chat-b",
                    hostID: fixture.mini.id,
                    promptPreview: "Done",
                    messagePreview: "Ready",
                    workingDirectory: nil,
                    createdAtUnixSeconds: 1_790_000_000,
                    questionItemID: nil
                ),
                in: main
            )
        }
        try #require(await waitUntil { headerReadStarted })

        workspace.detachWindow(main)
        let reopened = workspace.attachMainWindow()
        #expect(reopened === main)

        headerContinuation?.resume(returning: chatB)
        await notificationTask.value

        #expect(workspace.isShowingConversation(at: ConversationAddress(hostID: fixture.mini.id, threadID: "chat-a"),
                                                on: reopened.selectedScreen))
    }

    @Test
    func closingAndReopeningMainWindowCancelsPendingUncachedConversationLink() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        await gateway.holdThreadRead()
        let fixture = await WorkspaceFixture(miniGatewayPort: port)
        defer {
            await gateway.releaseHeldThreadRead()
            await fixture.cleanUp()
            await gateway.stop()
        }
        let workspace = fixture.workspace
        let main = workspace.attachMainWindow()
        defer { workspace.detachWindow(main) }
        let mainMini = try #require(main.screen(for: .init(hostID: fixture.mini.id)))
        mainMini.activeConversation = try fixture.thread("chat-a", updatedAt: 10)
        let opening = try #require(workspace.selectConversation(at: .init(hostID: fixture.mini.id, threadID: "chat-b"), in: main))
        await gateway.waitForHeldThreadRead()

        workspace.detachWindow(main)
        let reopened = workspace.attachMainWindow()
        #expect(reopened === main)

        await gateway.releaseHeldThreadRead()
        await opening.value

        #expect(workspace.isShowingConversation(at: ConversationAddress(hostID: fixture.mini.id, threadID: "chat-a"),
                                                on: reopened.selectedScreen))
    }

    @Test(arguments: [Supersession.cancellation, .navigation])
    func aSupersededQueuedEventCannotCancelANewerConversationSwitch(supersession: Supersession) async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let window = workspace.attachMainWindow()
        defer { workspace.detachWindow(window) }
        let mini = try #require(workspace.model(for: fixture.mini.id))
        let book = try #require(window.screen(for: .init(hostID: fixture.book.id)))
        book.activeConversation = try fixture.thread("book-open", updatedAt: 20)
        let address = ConversationAddress(hostID: fixture.book.id, threadID: "book-open")
        window.removeScreen(for: mini.target)
        #expect(window.selectedScreen == nil)
        let admittedGeneration = workspace.navigationGeneration
        let event = Task { @MainActor in
            #expect(workspace.switchConversation(to: address) == .changed)
            do {
                try await workspace.prepareWindowForExternalEvent(.quickAction(.init(action: .newChat)), in: window,
                    admittedGeneration: admittedGeneration)
                return false
            } catch is CancellationError { return true }
            catch { Issue.record("Unexpected event preparation failure: \(error)"); return false }
        }
        if case .cancellation = supersession { event.cancel() }

        #expect(await event.value)
        #expect(await waitUntil { workspace.isShowingConversation(at: address, on: window.selectedScreen) },
            "A superseded queued event must leave the newer conversation switch intact")
    }
}
