import Foundation
import Network
import Testing
@testable import RemoteCoderCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct GatewayEventPumpTests {
    @Test func browserHostStaysConnectedInBackgroundAndReconnectsAfterSocketLoss() async throws {
        var lifecycle = TargetLifecycle()
        _ = lifecycle.handle(.browserDictationHost(true))
        #expect(!lifecycle.handle(.appPhase(.background)).contains(.disconnect))
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostID = UUID()
        let sessions = ConversationSessions(hostID: hostID,
            sessionIndex: ConversationIndex(hostID: hostID, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let socket = try DeviceToolSocketFixture(declarationReply: .accepted)
        let port = try await socket.start()
        let binding = BrowserDictationConnection(host: BrowserDictationHost(), enabled: { true }, execute: { _ in
            BrowserDictationOutput(text: "text", model: "batch")
        })
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil, browserDictation: binding,
            holdsConnection: { true })
        let sink = LinkRecordingSink()
        let pump = GatewayEventPump(gateway: client, conversations: sessions, sink: sink)
        defer {
            let stopped = pump.stop()
            await client.retire()
            await socket.stop()
            for task in stopped { await task.value }
        }
        pump.startIfNeeded()
        #expect(await waitUntil { await client.isConnected })
        #expect(await client.isConnected)
        await socket.closeConnections(code: .protocolCode(.goingAway))
        #expect(await waitUntil(timeout: .seconds(10)) {
            let requests = await socket.recordedRequests
            return requests.filter { $0.method == "dictation/host/declare" }.count >= 2
        })
        #expect(await client.isConnected)
    }
    @Test(arguments: [false, true])
    func releasingBrowserDictationStopsOnlyItsOwnReconnectPump(chatNeeded: Bool) async throws {
        var lifecycle = TargetLifecycle()
        _ = lifecycle.handle(.presentation(TargetPresentation(presented: chatNeeded)))
        _ = lifecycle.handle(.browserDictationHost(true))
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostID = UUID()
        let sessions = ConversationSessions(hostID: hostID,
            sessionIndex: ConversationIndex(hostID: hostID, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let socket = try DeviceToolSocketFixture(declarationReply: .accepted)
        let port = try await socket.start()
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil)
        let sink = LinkRecordingSink()
        let pump = GatewayEventPump(gateway: client, conversations: sessions, sink: sink)
        defer {
            let stopped = pump.stop()
            await client.retire()
            await socket.stop()
            for task in stopped { await task.value }
        }
        if chatNeeded { pump.startIfNeeded() }
        pump.startForBrowserDictation()
        #expect(await waitUntil { await client.isConnected })
        _ = lifecycle.handle(.presentation(TargetPresentation(presented: false, drawerOpen: false)))
        _ = lifecycle.handle(.browserDictationHost(false))
        pump.releaseBrowserDictation()
        if chatNeeded {
            _ = lifecycle.handle(.presentation(TargetPresentation(presented: true)))
            let count = sink.healths.count
            try await socket.send(.notification(.init(method: "daemon/ready", params: .object([
                "notificationEpoch": .string("fixture"), "notificationSequence": .number(0)
            ]))))
            #expect(await waitUntil { sink.healths.count > count })
        }
        await socket.closeConnections(code: .protocolCode(.goingAway))
        if chatNeeded {
            #expect(await waitUntil(timeout: .seconds(10)) { await socket.acceptedConnections >= 2 })
        } else {
            try await Task.sleep(for: .seconds(2))
            #expect(await socket.acceptedConnections == 1)
        }
    }

    @Test func revisitingAChatKeepsItsPumpAfterDictationOptOut() async throws {
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostA = UUID()
        let hostB = UUID()
        let sessionsA = ConversationSessions(hostID: hostA,
            sessionIndex: ConversationIndex(hostID: hostA, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let sessionsB = ConversationSessions(hostID: hostB,
            sessionIndex: ConversationIndex(hostID: hostB, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let socketA = try DeviceToolSocketFixture(declarationReply: .accepted)
        let socketB = try DeviceToolSocketFixture(declarationReply: .accepted)
        let portA = try await socketA.start()
        let portB = try await socketB.start()
        let clientA = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(portA)")),
            authToken: "fixture", hostLabel: "A"), routes: nil)
        let clientB = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(portB)")),
            authToken: "fixture", hostLabel: "B"), routes: nil)
        let sinkA = LinkRecordingSink()
        let sinkB = LinkRecordingSink()
        let pumpA = GatewayEventPump(gateway: clientA, conversations: sessionsA, sink: sinkA)
        let pumpB = GatewayEventPump(gateway: clientB, conversations: sessionsB, sink: sinkB)
        defer {
            let stopped = pumpA.stop() + pumpB.stop()
            await clientA.retire()
            await clientB.retire()
            await socketA.stop()
            await socketB.stop()
            for task in stopped { await task.value }
        }
        var lifecycleA = TargetLifecycle()
        var lifecycleB = TargetLifecycle()
        _ = lifecycleA.handle(.presentation(TargetPresentation(presented: true)))
        _ = lifecycleA.handle(.hostPrepared)
        pumpA.startIfNeeded()
        await sinkA.waitForInitialReports()
        #expect(await clientA.isConnected)
        _ = lifecycleA.handle(.presentation(TargetPresentation(presented: false, drawerOpen: false)))
        _ = lifecycleB.handle(.presentation(TargetPresentation(presented: true)))
        pumpB.startIfNeeded()
        await sinkB.waitForInitialReports()
        #expect(await clientB.isConnected)
        _ = lifecycleA.handle(.browserDictationHost(true))
        _ = lifecycleB.handle(.browserDictationHost(true))
        pumpA.startForBrowserDictation()
        pumpB.startForBrowserDictation()
        _ = lifecycleA.handle(.browserDictationHost(false))
        _ = lifecycleB.handle(.browserDictationHost(false))
        pumpA.releaseBrowserDictation()
        pumpB.releaseBrowserDictation()
        _ = lifecycleB.handle(.presentation(TargetPresentation(presented: false, drawerOpen: false)))
        #expect(lifecycleA.handle(.presentation(TargetPresentation(presented: true))).isEmpty)
        let count = sinkA.healths.count
        try await socketA.send(.notification(.init(method: "daemon/ready", params: .object([
            "notificationEpoch": .string("fixture"), "notificationSequence": .number(0)
        ]))))
        #expect(await waitUntil { sinkA.healths.count > count })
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
        let socket = try DeviceToolSocketFixture(declarationReply: .accepted)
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
        try await withRecordingPump(timeouts: GatewayClient.Timeouts()) { client, socket, sink in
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
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostID = UUID()
        let sessions = ConversationSessions(hostID: hostID,
            sessionIndex: ConversationIndex(hostID: hostID, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let socket = try DeviceToolSocketFixture(declarationReply: .accepted)
        let port = try await socket.start()
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil)
        let sink = LinkRecordingSink()
        let pump = GatewayEventPump(gateway: client, conversations: sessions, sink: sink)
        defer {
            let stopped = pump.stop()
            await client.retire()
            await socket.stop()
            for task in stopped { await task.value }
        }
        try await client.connectIfNeeded()
        pump.startIfNeeded()
        await sink.waitForInitialReports()
        #expect(sink.links.last == .connected && sink.healths.count == 1)
        #expect(await socket.acceptedConnections == 1)
    }

    @Test func aGapRestartOnTheSameConnectionDoesNotApplyItsReadyAgain() async throws {
        try await withRecordingPump(timeouts: GatewayClient.Timeouts()) { _, socket, sink in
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
        try await withRecordingPump(timeouts: GatewayClient.Timeouts()) { _, socket, sink in
            #expect(sink.connectivity.last == .connected(.configured))

            await socket.closeBeforeReady(code: .privateCode(4012))
            await socket.closeConnections(code: .privateCode(4012))
            #expect(await waitUntil { sink.connectivity.last == .restarting })
            #expect(await waitUntil(timeout: .seconds(10)) { await socket.acceptedConnections >= 4 })
            #expect(sink.connectivity.last == .restarting)

            await socket.admitConnections()
            #expect(await waitUntil(timeout: .seconds(10)) { sink.connectivity.last == .connected(.configured) })
            #expect(!sink.connectivity.drop { $0 != .connected(.configured) }.contains(.disconnected))
        }
    }

    @Test func aDegradedGatewayConnectsWithItsHealthAndReconnectsFullyAfterItsRestartClose() async throws {
        let codexDown = ProviderHealth([.codex: .unavailable(reason: "Codex sign-in needed"), .claude: .ready])
        try await withRecordingPump(timeouts: GatewayClient.Timeouts()) { client, socket, sink in
            #expect(sink.connectivity.last == .connected(.configured) && sink.healths == [nil])

            await socket.advertiseProviders(.object([
                "codex": .object(["state": .string("unavailable"), "reason": .string("Codex sign-in needed")]),
                "claude": .object(["state": .string("ready")])]))
            await socket.fail("model/list", with: .init(code: -32003, data: .object([
                "kind": .string("providerUnavailable"), "retryable": .bool(false),
                "provider": .string("codex"), "reason": .string("Codex sign-in needed")]), message: "Codex is unavailable"))
            await socket.closeConnections(code: .privateCode(4012))
            #expect(await waitUntil(timeout: .seconds(10)) { sink.healths.last == codexDown })
            #expect(sink.connectivity.last == .connected(.configured))
            let failure = await #expect(throws: GatewayRPCFailure.self) { try await client.listModels(cursor: nil) }
            #expect(failure?.kind == .providerUnavailable(provider: .codex, reason: "Codex sign-in needed"))
            #expect(failure?.localizedDescription == "Codex sign-in needed")

            await socket.advertiseProviders(.object(["codex": .object(["state": .string("ready")]),
                                                     "claude": .object(["state": .string("ready")])]))
            await socket.fail("model/list", with: nil)
            await socket.setResult(.object(["data": .array([]), "nextCursor": .null]), method: "model/list")
            await socket.closeConnections(code: .privateCode(4012))
            #expect(await waitUntil(timeout: .seconds(10)) { sink.healths.last == ProviderHealth([.codex: .ready, .claude: .ready]) })
            #expect(sink.connectivity.last == .connected(.configured))
            _ = try await client.listModels(cursor: nil)
        }
    }

    @Test func aRestartThatOutlastsItsWindowReadsAsUnreachableWhileTheGatewayStillRefuses() async throws {
        var timeouts = GatewayClient.Timeouts()
        timeouts.restartWindow = .seconds(1)
        try await withRecordingPump(timeouts: timeouts) { client, socket, sink in
            try #require(sink.connectivity.last == .connected(.configured))
            var events = await client.connectionEvents().makeAsyncIterator()
            await socket.closeBeforeReady(code: .privateCode(4012))
            await socket.closeConnections(code: .privateCode(4012))
            #expect(await events.next() == .restarting)
            #expect((await events.next())?.failureCause == .noAnswer)
            try #require(await waitUntil(timeout: .seconds(30)) { sink.connectivity.last?.failureCause != nil })
            #expect(sink.connectivity.contains(.restarting))
            #expect(await socket.acceptedConnections >= 2)
            let error = await #expect(throws: GatewayClient.ClientError.self) { try await client.connectIfNeeded() }
            #expect({ if case .gatewayNotReady = error { true } else { false } }())
            #expect(await client.connectivity.failureCause == .noAnswer)
        }
    }

    @Test func requestsDuringARefusalJoinTheScheduledAttemptOrFailFastInsteadOfDialing() async throws {
        var timeouts = GatewayClient.Timeouts()
        timeouts.request = .seconds(1)
        try await withRecordingPump(timeouts: timeouts) { client, socket, sink in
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

    private func withRecordingPump(timeouts: GatewayClient.Timeouts,
                                   _ body: (GatewayClient, DeviceToolSocketFixture, LinkRecordingSink) async throws -> Void)
        async throws {
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let hostID = UUID()
        let sessions = ConversationSessions(hostID: hostID,
            sessionIndex: ConversationIndex(hostID: hostID, storage: temporary.storage),
            contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        let socket = try DeviceToolSocketFixture(declarationReply: .accepted)
        let port = try await socket.start()
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil, timeouts: timeouts)
        let sink = LinkRecordingSink()
        let pump = GatewayEventPump(gateway: client, conversations: sessions, sink: sink)
        defer {
            let stopped = pump.stop()
            await client.retire()
            await socket.stop()
            for task in stopped { await task.value }
        }
        pump.startIfNeeded()
        await sink.waitForConnectionStart()
        try await client.connectIfNeeded()
        await sink.waitForInitialReports()
        try await body(client, socket, sink)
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
