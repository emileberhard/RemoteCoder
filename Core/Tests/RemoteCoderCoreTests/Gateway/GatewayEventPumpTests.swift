import Foundation
import Network
import Testing
@testable import RemoteCoderCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct GatewayEventPumpTests {
    @Test func aBrowserHostRedeclaresAfterSocketLoss() async throws {
        let binding = BrowserDictationConnection(host: BrowserDictationHost(), enabled: { true }, execute: { _ in
            BrowserDictationOutput(text: "text", model: "batch")
        })
        try await withRecordingPump(browserDictation: binding) { client, socket, _, _ in
            _ = await socket.requests.first { @Sendable in $0.method == "dictation/host/declare" }
            await socket.closeConnections(code: .protocolCode(.goingAway))
            let declared = await socket.requests.first { @Sendable in $0.method == "dictation/host/declare" }
            #expect(declared?.params == .object(["serving": .bool(true)]))
            #expect(await client.isConnected)
        }
    }

    @Test(arguments: [false, true])
    func releasingBrowserDictationStopsOnlyItsOwnReconnectPump(chatNeeded: Bool) async throws {
        try await withRecordingPump(start: { pump, _ in
            if chatNeeded { pump.startIfNeeded() }
            pump.startForBrowserDictation()
        }) { _, socket, sink, pump in
            pump.releaseBrowserDictation()
            guard chatNeeded else { #expect(pump.stop().isEmpty); return }
            let count = sink.healths.count
            try await socket.send(.notification(.init(method: "daemon/ready", params: .object([
                "notificationEpoch": .string("fixture"), "notificationSequence": .number(0)
            ]))))
            #expect(await waitUntil { sink.healths.count > count })
        }
    }

    @Test func retiringAnExplicitReplayReleasesItsClaimForTheReplacementPump() async throws {
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostID = UUID()
        let sessions = ConversationSessions(hostID: hostID,
            sessionIndex: ConversationIndex(hostID: hostID, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let owner = await sessions.session(threadID: "claude_b")
        defer { await sessions.invalidate(threadID: "claude_b") }
        let socket = try DeviceToolSocketFixture()
        let port = try await socket.start()
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil)
        let sink = PausedReplaySink(sessions: sessions)
        let pump = GatewayEventPump(gateway: client, conversations: sessions, sink: sink)
        defer {
            sink.releaseDelivery()
            let stopped = pump.stop()
            await client.retire()
            await socket.stop()
            for task in stopped { await task.value }
        }
        pump.startIfNeeded()
        try #require(await sink.links.stream.first { @Sendable link in link == .connected } != nil)
        let turns = TurnRegistry()
        _ = turns.adopt(threadID: "claude_b", turnID: "turn-b")
        let jobID = try #require(turns.turn(forThread: "claude_b")?.jobID)
        try #require(turns.claimReplay(jobID: jobID))
        let replay = Task {
            do {
                try await pump.replayThread(afterSequence: 0, epoch: "fixture", threadID: "claude_b", limit: 2_000)
                return false
            } catch is CancellationError {
                turns.releaseReplay(jobID: jobID)
                return true
            } catch {
                turns.releaseReplay(jobID: jobID)
                Issue.record(error)
                return false
            }
        }
        defer { sink.releaseDelivery(); replay.cancel(); _ = await replay.value }
        try #require(await sink.delivery.stream.first { @Sendable _ in true } != nil)
        let oldTasks = pump.stop()
        defer { for task in oldTasks { await task.value } }
        pump.startIfNeeded()
        sink.releaseDelivery()
        #expect(await replay.value)
        #expect(!replay.isCancelled)
        #expect(await owner.snapshot().messages.isEmpty)

        try #require(turns.claimReplay(jobID: jobID))
        try await pump.replayThread(afterSequence: 0, epoch: "fixture", threadID: "claude_b", limit: 2_000)
        #expect(await owner.snapshot().messages.map(\.text) == ["Recovered answer"])
        #expect(await socket.recordedRequests.filter { $0.method == "daemon/replayNotifications" }.count == 2)
    }

    @Test func aStalledRouteIsReplacedWithoutReportingALostLinkAndReplaysFromItsCursor() async throws {
        try await withRecordingPump { client, socket, sink, _ in
            #expect(sink.links.last == .connected)
            let original = try #require(await client.connectionIdentity)
            let disconnections = await client.disconnections
            try await socket.send(.notification(.init(method: "daemon/ready",
                params: .object(["notificationEpoch": .string("fixture"), "notificationSequence": .number(5)]))))
            await socket.stallExistingConnections()
            #expect(await waitUntil(timeout: .seconds(10)) {
                await socket.recordedRequests.contains { $0.method == "daemon/replayNotifications" }
            })
            let replay = await socket.recordedRequests.first { $0.method == "daemon/replayNotifications" }
            #expect(replay?.params?.objectValue?["afterSequence"] == .number(5))
            #expect(await waitUntil { sink.replayedEvents == 1 })
            #expect(await socket.acceptedConnections == 2)
            #expect(try #require(await client.connectionIdentity) != original)
            #expect(await client.disconnections == disconnections)
            #expect(!sink.links.contains(.disconnected))
            #expect(!sink.links.contains(.reconnecting))
            #expect(sink.links.last == .connected)
        }
    }

    @Test func aPumpStartedOnAnOpenConnectionStillAppliesItsReady() async throws {
        try await withRecordingPump(start: { pump, client in
            try await client.connectIfNeeded()
            pump.startIfNeeded()
        }) { _, socket, sink, _ in
            #expect(sink.links.last == .connected && sink.healths.count == 1)
            #expect(await socket.acceptedConnections == 1)
        }
    }

    @Test func aGapRestartOnTheSameConnectionDoesNotApplyItsReadyAgain() async throws {
        try await withRecordingPump { _, socket, sink, _ in
            let warning = #"{"method":"gateway/warning","params":{"kind":"contextCompaction","message":"m"}}"#
            sink.holdsWarnings = true
            try await socket.sendFrame(warning)
            #expect(await waitUntil { sink.isHoldingWarning })
            for sequence in 1...600 {
                try await socket.sendFrame(#"{"method":"item/completed","rcSequence":\#(sequence),"params":{"threadId":"t","turnId":"u"}}"#)
            }
            #expect(await waitUntil(timeout: .seconds(10)) { sink.gaps > 0 })
            sink.releaseWarnings()
            #expect(await waitUntil(timeout: .seconds(10)) {
                await socket.recordedRequests.contains { $0.method == "daemon/replayNotifications" }
            })
            try await socket.sendFrame(warning)
            #expect(await waitUntil { sink.warnings == 2 })
            #expect(sink.healths.count == 1)
            #expect(!sink.links.contains(.reconnecting))
            #expect(await socket.acceptedConnections == 1)
        }
    }

    @Test func aPlannedRestartReadsAsRestartingUntilTheGatewayAdmitsTheClientAgain() async throws {
        try await withRecordingPump { _, socket, sink, _ in
            #expect(sink.connectivity.last == .connected(.configured))

            await socket.closeBeforeReady(code: .privateCode(4012))
            await socket.closeConnections(code: .privateCode(4012))
            #expect(await waitUntil { sink.connectivity.last == .restarting })
            #expect(await waitUntil(timeout: .seconds(10)) { await socket.acceptedConnections >= 3 })
            #expect(sink.connectivity.last == .restarting)

            await socket.advertiseProviders(.object([
                "codex": .object(["state": .string("unavailable"), "reason": .string("Codex sign-in needed")]),
                "claude": .object(["state": .string("ready")])]))
            await socket.admitConnections()
            #expect(await waitUntil(timeout: .seconds(10)) { sink.connectivity.last == .connected(.configured) })
            #expect(await waitUntil {
                sink.healths.last == ProviderHealth([.codex: .unavailable(reason: "Codex sign-in needed"), .claude: .ready])
            })
            #expect(!sink.connectivity.drop { $0 != .connected(.configured) }.contains(.disconnected))
        }
    }

    @Test func aRestartThatOutlastsItsWindowReadsAsUnreachableWhileTheGatewayStillRefuses() async throws {
        var timeouts = GatewayClient.Timeouts()
        timeouts.restartWindow = .milliseconds(200)
        try await withRecordingPump(timeouts: timeouts) { client, socket, sink, _ in
            try #require(sink.connectivity.last == .connected(.configured))
            var events = await client.connectionEvents().makeAsyncIterator()
            await socket.closeBeforeReady(code: .privateCode(4012))
            await socket.closeConnections(code: .privateCode(4012))
            #expect(await events.next() == .restarting)
            #expect((await events.next())?.failureCause == .noAnswer)
            try #require(await waitUntil(timeout: .seconds(30)) { sink.connectivity.last?.failureCause != nil })
            #expect(sink.connectivity.contains(.restarting))
            #expect(await socket.acceptedConnections >= 2)
        }
    }

    @Test func requestsDuringARefusalJoinTheScheduledAttemptOrFailFastInsteadOfDialing() async throws {
        var timeouts = GatewayClient.Timeouts()
        timeouts.request = .seconds(1)
        try await withRecordingPump(timeouts: timeouts) { client, socket, sink, _ in
            try #require(sink.connectivity.last == .connected(.configured))
            await socket.closeBeforeReady()
            await socket.closeConnections(code: .protocolCode(.internalServerError))
            try #require(await waitUntil { sink.connectivity.last?.failureCause != nil })

            let before = await socket.acceptedConnections
            for _ in 0..<10 { _ = try? await client.listModels(cursor: nil) }
            #expect(await socket.acceptedConnections - before <= 3)

            await socket.admitConnections()
            try #require(await waitUntil(timeout: .seconds(20)) { sink.connectivity.last == .connected(.configured) })
            var events = await client.connectionEvents().makeAsyncIterator()
            await client.disconnect()
            #expect(await events.next() == .disconnected)
        }
    }

    private func withRecordingPump(
        timeouts: GatewayClient.Timeouts = .init(), browserDictation: BrowserDictationConnection? = nil,
        start: @MainActor (GatewayEventPump, GatewayClient) async throws -> Void = { pump, _ in pump.startIfNeeded() },
        _ body: (GatewayClient, DeviceToolSocketFixture, LinkRecordingSink, GatewayEventPump) async throws -> Void
    ) async throws {
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostID = UUID()
        let sessions = ConversationSessions(hostID: hostID,
            sessionIndex: ConversationIndex(hostID: hostID, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let socket = try DeviceToolSocketFixture()
        let port = try await socket.start()
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil, timeouts: timeouts,
            browserDictation: browserDictation, holdsConnection: { browserDictation != nil })
        let sink = LinkRecordingSink()
        let pump = GatewayEventPump(gateway: client, conversations: sessions, sink: sink)
        defer {
            let stopped = pump.stop()
            await client.retire()
            await socket.stop()
            for task in stopped { await task.value }
        }
        try await start(pump, client)
        await sink.waitForConnectionStart()
        try await client.connectIfNeeded()
        await sink.waitForInitialReports()
        try await body(client, socket, sink, pump)
    }
}

@MainActor
private final class LinkRecordingSink: GatewayEventSink {
    let isRetired = false
    let acceptsConnectionReports = true
    private(set) var links: [GatewayEventPump.Link] = []
    private(set) var connectivity: [GatewayConnectivity] = []
    private(set) var replayedEvents = 0
    private(set) var healths: [ProviderHealth?] = []
    private(set) var warnings = 0
    private(set) var gaps = 0
    var holdsWarnings = false
    private var heldWarning: CheckedContinuation<Void, Never>?
    var isHoldingWarning: Bool { heldWarning != nil }
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func waitForConnectionStart() async {
        var updates = changes.stream.makeAsyncIterator()
        while links.isEmpty { guard await updates.next() != nil else { return } }
    }
    func waitForInitialReports() async {
        var updates = changes.stream.makeAsyncIterator()
        while links.last != .connected || connectivity.last != .connected(.configured) || healths.isEmpty {
            guard await updates.next() != nil else { return }
        }
    }
    func gatewayConnectionChanged(_ link: GatewayEventPump.Link, connection: UUID?) {
        links.append(link)
        changes.continuation.yield(())
    }
    func gatewayConnectivityChanged(_ connectivity: GatewayConnectivity) {
        if self.connectivity.last != connectivity { self.connectivity.append(connectivity) }
        changes.continuation.yield(())
    }
    func gatewayNetworkPathChanged() {}
    func gatewayActivityRefreshRequested() {}
    func apply(gatewayEvent event: RoutedGatewayEvent, replay: Bool) async {
        if replay { replayedEvents += 1 }
        if case .providerHealth(let health) = event, !replay { healths.append(health) }
        if case .warning = event {
            warnings += 1
            if holdsWarnings { await withCheckedContinuation { heldWarning = $0 } }
        }
        changes.continuation.yield(())
    }
    func releaseWarnings() {
        holdsWarnings = false
        heldWarning?.resume()
        heldWarning = nil
    }
    func gatewayThreadClosed(_ threadID: String, receipt: GatewayWireReceipt?) {}
    func gatewayQuestionsChanged(_ change: ServerNotification.QuestionsChanged) {}
    func defersReplay(_ event: RoutedGatewayEvent) -> Bool { false }
    func reconcile(gap: ReplayProgress.Gap) async { gaps += 1 }
}

@MainActor
private final class PausedReplaySink: GatewayEventSink {
    let isRetired = false
    let acceptsConnectionReports = true
    let links = AsyncStream<GatewayEventPump.Link>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var paused = true
    private var continuation: CheckedContinuation<Void, Never>?
    private let sessions: ConversationSessions

    init(sessions: ConversationSessions) { self.sessions = sessions }

    let delivery = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func releaseDelivery() {
        paused = false
        continuation?.resume()
        continuation = nil
    }

    func apply(gatewayEvent event: RoutedGatewayEvent, replay: Bool) async {
        switch event {
        case .providerHealth: return
        default: break
        }
        #expect(replay)
        if paused {
            await withCheckedContinuation {
                continuation = $0
                delivery.continuation.yield(())
            }
        }
        guard GatewayEventPump.delivery?.isCurrent == true else { return }
        guard case .turnEvent(let event) = event else { Issue.record("Expected a replayed turn event"); return }
        await sessions.ingest(event, replay: replay)
    }

    func gatewayConnectionChanged(_ link: GatewayEventPump.Link, connection: UUID?) { links.continuation.yield(link) }
    func gatewayConnectivityChanged(_ connectivity: GatewayConnectivity) {}
    func gatewayNetworkPathChanged() {}
    func gatewayActivityRefreshRequested() {}
    func gatewayThreadClosed(_ threadID: String, receipt: GatewayWireReceipt?) {}
    func gatewayQuestionsChanged(_ change: ServerNotification.QuestionsChanged) {}
    func defersReplay(_ event: RoutedGatewayEvent) -> Bool { false }
    func reconcile(gap: ReplayProgress.Gap) async {}
}

private extension GatewayConnectivity {
    var failureCause: GatewayConnectionFailure? {
        if case .unreachable(let failure) = self { failure } else { nil }
    }
}

private extension GatewayConnectionEvent {
    var failureCause: GatewayConnectionFailure? {
        if case .unreachable(let failure) = self { failure } else { nil }
    }
}
