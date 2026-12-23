import Foundation
import Testing
@testable import RemoteCoder

struct RemoteCoderDeepLinksTests {
    private let hostID = UUID()
    private let accountID = UUID()

    @Test func legacyEnrollmentLinksResolveToTheirHostAndThread() throws {
        let link = RemoteCoderConversationLink(hostID: hostID, destination: .thread("thread/1 a"))
        let url = RemoteCoderDeepLinks.url(for: link)
        #expect(RemoteCoderDeepLinks.conversation(from: url) == link)
        var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        components.queryItems?.append(URLQueryItem(name: "account", value: accountID.uuidString))
        #expect(RemoteCoderDeepLinks.conversation(from: try #require(components.url)) == link)
    }

    @Test func aSearchLinkRoundTripsItsExactItemKeyAndRejectsDuplicateIdentities() throws {
        let itemKey = "host:claude:home:thread@item:1/2 & 3"
        let link = RemoteCoderConversationLink(hostID: hostID, destination: .thread("thread/1 a", itemKey: itemKey))
        let url = RemoteCoderDeepLinks.url(for: link)
        #expect(url.path == "/conversation")
        #expect(ExternalEvent(url: url) == .openConversation(.init(hostID: hostID, threadID: "thread/1 a"),
            opening: .init(itemKey: itemKey, findTerm: nil)))
        var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        components.path = "/open"
        #expect(ExternalEvent(url: try #require(components.url)) == nil)
        components.path = url.path
        components.queryItems?.append(URLQueryItem(name: "host", value: UUID().uuidString))
        #expect(ExternalEvent(url: try #require(components.url)) == nil)
    }

    @Test func conversationDraftIsDecodedOnceAndCannotBeRepeated() throws {
        let link = RemoteCoderConversationLink(hostID: hostID, destination: .thread("one", itemKey: "two"), draft: "C++ & å\n%26")
        #expect(RemoteCoderDeepLinks.conversation(from: RemoteCoderDeepLinks.url(for: link)) == link)
        let url = try #require(URL(string: "remotecoder://chat/conversation?host=\(hostID)&thread=one&item=two&draft=C%2B+%20%26%20%C3%A5%0A%2526"))
        #expect(ExternalEvent(url: url) == .openConversation(.init(hostID: hostID, threadID: "one"),
            opening: .init(itemKey: "two", findTerm: nil), draft: link.draft))
        #expect(ExternalEvent(url: url.appending(queryItems: [.init(name: "draft", value: "extra")])) == nil)
    }

    @Test func newDraftLinksRequireOneAbsoluteDirectoryAndNoThreadOrItem() throws {
        let link = RemoteCoderConversationLink(hostID: hostID, destination: .newChat(workingDirectory: "/work/a & b"), draft: "Why?")
        let url = RemoteCoderDeepLinks.url(for: link)
        #expect(ExternalEvent(url: url) == .newConversation(hostID: hostID, workingDirectory: "/work/a & b", draft: "Why?"))
        for key in ["cwd", "thread", "item"] {
            #expect(ExternalEvent(url: url.appending(queryItems: [.init(name: key, value: "/other")])) == nil)
        }
        let relative = try #require(URL(string: "remotecoder://chat/conversation?host=\(hostID)&cwd=relative"))
        #expect(ExternalEvent(url: relative) == nil)
    }

    @Test func aVoiceCallLinkPresentsOnlyThatCall() {
        let callID = UUID()
        let url = RemoteCoderDeepLinks.url(forVoiceCall: callID)
        #expect(ExternalEvent(url: url) == .presentVoiceCall(callID))
        #expect(RemoteCoderDeepLinks.request(from: url) == nil)
    }

    @Test func aLinkWithoutAHostOrThreadIsNotAConversation() {
        #expect(RemoteCoderDeepLinks.conversation(from: RemoteCoderDeepLinks.openApp) == nil)
        #expect(RemoteCoderDeepLinks.conversation(from: URL(string: "remotecoder://chat/conversation?host=nope&thread=t")!) == nil)
        #expect(RemoteCoderDeepLinks.conversation(from: URL(string: "remotecoder://chat/conversation?host=\(hostID)")!) == nil)
    }

    @Test func attentionRowsLinkToTheirOwnHostConversation() {
        typealias Attention = RemoteCoderActiveTasksAttributes.ContentState.Attention
        let otherHostID = UUID()
        let attributes = RemoteCoderActiveTasksAttributes(startedAt: .distantPast, coordinatorID: nil)
        let rows = [hostID, otherHostID].map { host in
            Attention(hostID: host, threadID: "same-thread", title: "Result", reason: .finishedUnread,
                      completedAtUnixSeconds: 20)
        }
        #expect(Set(rows.map(\.id)).count == 2)
        #expect(rows.map { attributes.url(for: $0).flatMap(RemoteCoderDeepLinks.conversation(from:)) } == [
            RemoteCoderConversationLink(hostID: hostID, destination: .thread("same-thread")),
            RemoteCoderConversationLink(hostID: otherHostID, destination: .thread("same-thread")),
        ])
    }

    @Test func aTapOpensTheLeadRowElseTheApp() {
        typealias State = RemoteCoderActiveTasksAttributes.ContentState
        func state(_ attention: [State.Attention]?, running: [State.Running]? = nil) -> State {
            State(activeTaskCount: 1, running: running, attention: attention, attentionCount: attention?.count,
                  unavailableHostIDs: nil, updatedAtUnixSeconds: 0)
        }
        let attributes = RemoteCoderActiveTasksAttributes(startedAt: .distantPast, coordinatorID: nil)
        let lead = State.Attention(hostID: hostID, threadID: "lead", title: nil, reason: .question,
                                   completedAtUnixSeconds: nil)
        let next = State.Attention(hostID: hostID, threadID: "next", title: nil, reason: .finishedUnread,
                                   completedAtUnixSeconds: 10)
        let hostless = State.Attention(hostID: nil, threadID: "lead", title: nil, reason: .question,
                                       completedAtUnixSeconds: nil)

        #expect(RemoteCoderDeepLinks.conversation(from: attributes.tapURL(for: state([lead, next])))
            == RemoteCoderConversationLink(hostID: hostID, destination: .thread("lead")))
        let running = State.Running(hostID: hostID, threadID: "busy", title: nil, startedAtUnixSeconds: 5)
        #expect(attributes.tapURL(for: state([lead], running: [running])) == attributes.url(for: lead))
        #expect(RemoteCoderDeepLinks.conversation(from: attributes.tapURL(for: state([], running: [running])))
            == RemoteCoderConversationLink(hostID: hostID, destination: .thread("busy")))
        #expect(attributes.tapURL(for: state(nil)) == RemoteCoderDeepLinks.openApp)
        #expect(attributes.tapURL(for: state([])) == RemoteCoderDeepLinks.openApp)
        #expect(attributes.tapURL(for: state([hostless])) == RemoteCoderDeepLinks.openApp)
    }
}
