import Foundation
import SwiftUI
import Testing
import UserNotifications
@testable import RemoteCoder

@MainActor
struct ChatWorkspaceLifecycleTests {
    @Test func brokerNotificationUsesOneWorkspaceSurfaceAcrossHostsAndLifecycle() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let mini = try #require(workspace.screen(for: fixture.mini.id))
        mini.setActiveSessionID("shared")
        func receive(_ payload: TaskCompletionNotificationPayload, active: Bool = true) async throws -> Bool {
            let json = try String(decoding: JSONEncoder().encode(payload), as: UTF8.self)
            return await !RemoteCoderAppDelegate.foregroundNotificationOptions(
                userInfo: [TaskCompletionNotificationConstants.userInfoPayloadKey: json],
                applicationIsActive: { active }, workspace: workspace
            ).isEmpty
        }
        func payload(_ event: String, host: UUID, question: String? = nil) -> TaskCompletionNotificationPayload {
            TaskCompletionNotificationPayload(eventID: event, source: .claude,
                outcome: question == nil ? .success : nil, conversationID: nil, sessionID: "shared", hostID: host,
                promptPreview: "Prompt", messagePreview: "Reply", workingDirectory: nil,
                createdAtUnixSeconds: 1_790_000_000, questionItemID: question)
        }
        // UIKit inactivity (including a lock transition) delegates this delivery
        // to the system even when the selected conversation has not changed.
        let inactiveOpen = payload("inactive-open", host: fixture.mini.id)
        #expect(try await receive(inactiveOpen, active: false))
        #expect(workspace.notifications.banner == nil)
        let open = payload("open", host: fixture.mini.id)
        #expect(try await !receive(open))
        #expect(workspace.notifications.banner == nil)
        let otherHost = payload("other-host", host: fixture.book.id)
        #expect(try await !receive(otherHost))
        #expect(workspace.notifications.banner?.payload == otherHost)
        workspace.notifications.dismiss()
        #expect(workspace.notifications.banner == nil)
        // A delayed duplicate cannot become a system alert after an in-app banner.
        #expect(try await !receive(otherHost, active: false))
        let background = payload("background", host: fixture.book.id)
        #expect(try await receive(background, active: false))
        #expect(try await !receive(background))
        #expect(workspace.notifications.banner == nil)
        // A newly delivered delayed push is presented once; socket replay never
        // creates a competing banner or depends on comparing the two hosts' clocks.
        let delayed = payload("delayed", host: fixture.book.id)
        #expect(try await !receive(delayed))
        #expect(workspace.notifications.banner?.payload == delayed)
        let book = try #require(workspace.screen(for: fixture.book.id))
        book.setActiveSessionID("shared")
        workspace.select(hostID: fixture.book.id)
        #expect(workspace.notifications.banner == nil)
        #expect(try await !receive(delayed))
        let question = payload("question:1", host: fixture.mini.id, question: "question-1")
        _ = try await receive(question)
        #expect(workspace.notifications.banner?.payload?.questionItemID == "question-1")
        #expect(workspace.notifications.banner?.delivery.title == "Claude has a question")
    }

    @Test func malformedAndGenericCallbacksUseInAppCopyWithoutNavigation() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let malformed: [AnyHashable: Any] = [TaskCompletionNotificationConstants.userInfoPayloadKey: "{private-content"]
        let options = await RemoteCoderAppDelegate.foregroundNotificationOptions(userInfo: malformed,
            title: "Root alert", body: "Delivered copy", applicationIsActive: { true }, workspace: workspace)
        #expect(options.isEmpty)
        #expect(workspace.notifications.banner?.delivery.title == "Root alert")
        #expect(workspace.notifications.banner?.delivery.body == "Delivered copy")
        #expect(workspace.notifications.banner?.payload == nil)
        await workspace.handleCompletionNotificationTap(payloadJSON: "{private-content")
        #expect(workspace.notificationRoutingError?.contains("no readable conversation identity") == true)
        let wrongType = await RemoteCoderAppDelegate.foregroundNotificationOptions(
            userInfo: [TaskCompletionNotificationConstants.userInfoPayloadKey: 42],
            title: "Unmapped alert", body: "Delivered copy", applicationIsActive: { true }, workspace: workspace)
        #expect(wrongType.isEmpty)
        #expect(workspace.notifications.banner?.delivery.title == "Unmapped alert")
        #expect(workspace.notifications.banner?.delivery.body == "Delivered copy")
        #expect(workspace.notifications.banner?.payload == nil)
        let generic = await RemoteCoderAppDelegate.foregroundNotificationOptions(userInfo: [:],
            title: "Agent update", body: "Ready", applicationIsActive: { true }, workspace: workspace)
        #expect(generic.isEmpty)
        #expect(workspace.notifications.banner?.delivery.title == "Agent update")
        #expect(workspace.notifications.banner?.delivery.body == "Ready")
        #expect(workspace.notifications.banner?.payload == nil)
        let audio = await RemoteCoderAppDelegate.foregroundNotificationOptions(
            userInfo: ["audio_url": "https://example.test/audio", "audio_filename": "speech.caf"],
            title: "Spoken update", body: "Ready", applicationIsActive: { true }, workspace: workspace)
        #expect(audio.contains(.sound))
        #expect(!audio.contains(.banner) && !audio.contains(.list))
        // Expiry is owned by the actual renderer, not an invisible receipt.
        #expect(workspace.notifications.banner != nil)
        workspace.notifications.dismiss()
        let inactive = await RemoteCoderAppDelegate.foregroundNotificationOptions(userInfo: [:],
            title: "Inactive update", body: "Ready", applicationIsActive: { false }, workspace: workspace)
        #expect(!inactive.isEmpty)
        #expect(workspace.notifications.banner == nil)
    }

    @Test func returningToAChatStartsAtItsLatestMessages() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let workspace = fixture.workspace
        let book = try #require(workspace.screen(for: fixture.book.id))
        let address = ConversationAddress(hostID: fixture.book.id, threadID: "open")
        await book.target.conversationList.record(try fixture.thread(address.threadID, updatedAt: 1))
        workspace.selectConversation(at: address)
        book.requestTranscriptRow("last-send", anchor: .top, motion: .animated)
        let visit = book.transcriptReadingPosition
        workspace.select(hostID: fixture.mini.id)
        workspace.selectConversation(at: address)
        #expect(workspace.selectedScreen === book)
        #expect(book.pendingTranscriptRequest == nil)
        #expect(book.transcriptReadingPosition !== visit)
    }
}
