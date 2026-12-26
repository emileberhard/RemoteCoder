#if RC_PERF_HARNESS
import Foundation
import UIKit

struct PerfJourney: Decodable {
    enum Step: String, Decodable { case drawer, swipe, open, newChat, type, dictate, watch, watchType, history }

    let host: UUID
    let threads: [String]
    let steps: [Step]
    let repeats: Int
    let arms: [String]
    let graphTraceLevel: UInt32?
    let lingerSeconds: Double?
    let recording: String?
    let flicks: Int?
    let flickPauseMs: Int?

    static let requested: PerfJourney? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-perfJourney"), arguments.indices.contains(flag + 1) else { return nil }
        let text = arguments[flag + 1]
        do { return try JSONDecoder().decode(PerfJourney.self, from: Data(text.utf8)) }
        catch { preconditionFailure("The requested journey is invalid: \(error)") }
    }()
}

@MainActor
final class PerfJourneyRun {
    private enum Failure: Error { case notLoaded(String), noComposer, composerHasDraft, noRecording, drewNoFrame(String), noSwipe, excessiveDrawerRowUpdates(Int) }

    private let journey: PerfJourney
    private let harness: PerfHarness
    private let workspace: ChatWorkspaceModel
    let meter: PerfMeter
    private var round = 0
    private var arm = ""

    init(_ journey: PerfJourney, harness: PerfHarness, workspace: ChatWorkspaceModel) {
        self.journey = journey
        self.harness = harness
        self.workspace = workspace
        meter = PerfMeter { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first }
    }

    func run() async {
        do {
            for arm in journey.arms + [""] { try PerfBuild.apply(arm) }
            try await measure { try await meter.measureLaunch(limit: .seconds(10)) {
                guard await meter.marked(limit: .seconds(20)) else { throw Failure.notLoaded("the conversation at launch; leave one open on the phone first") }
            } }
            _ = await meter.rest(.seconds(1), limit: .seconds(8))
            try await show(journey.threads[0])
            for step in journey.steps { try await perform(step) }
            let trace = try journey.graphTraceLevel.map { try PerfGraphTrace(level: $0, directory: PerfHarness.directory) }
            for round in 1...journey.repeats {
                self.round = round
                for arm in round.isMultiple(of: 2) ? journey.arms.reversed() : journey.arms {
                    if arm != self.arm {
                        self.arm = arm
                        try PerfBuild.apply(arm)
                        workspace.keyWindow.crossfade.pages?.releaseKeptPages()
                        for thread in journey.threads.prefix(2).reversed() { try await show(thread) }
                    }
                    for step in journey.steps { try await perform(step) }
                }
            }
            trace?.stop()
            print("PERF-DONE footprintMB=\(ProcessMetrics.megabytes(ProcessMetrics.footprint()) ?? 0)")
        } catch { print("PERF-FAILED \(error)") }
        fflush(stdout)
        try? await Task.sleep(for: .seconds(journey.lingerSeconds ?? 0))
        exit(0)
    }

    private func show(_ thread: String) async throws {
        workspace.selectConversation(at: address(thread))
        try await load(address(thread))
        _ = await meter.rest(.milliseconds(500), limit: .seconds(6))
    }

    private func perform(_ step: PerfJourney.Step) async throws {
        switch step {
        case .drawer:
            let startsOpen = harness.isSidebarOpen
            try await moveSidebar(open: !startsOpen)
            try await moveSidebar(open: startsOpen)
        case .swipe:
            if harness.isSidebarOpen { _ = try await harness.performSidebarOpen(false) }
            let initialBodies = PerfBuild.counters["drawer.rowBody", default: 0]
            harness.outdateSidebar()
            _ = await meter.rest(.milliseconds(300), limit: .seconds(2))
            try await swipeSidebar(open: true)
            let updates = PerfBuild.counters["drawer.rowBody", default: 0] - initialBodies
            guard round == 0 || updates <= 10 else { throw Failure.excessiveDrawerRowUpdates(updates) }
            try await swipeSidebar(open: false)
        case .open:
            for thread in journey.threads.dropFirst() + [journey.threads[0]] {
                if !harness.isSidebarOpen { try await moveSidebar(open: true) }
                try await measure { try await meter.measure("open", detail: String(thread.suffix(8))) { _ = try await harness.performRowSelection(address(thread)) } }
            }
        case .newChat:
            if !harness.isSidebarOpen { try await moveSidebar(open: true) }
            try await measure { try await meter.measure("new-chat") { try await harness.performNewChat(on: journey.host) } }
            try await show(journey.threads[0])
        case .type:
            let composer = try emptyComposer()
            try await measure { try await meter.measure("keyboard") { composer.becomeFirstResponder() } }
            try await measure { try await meter.measure("type") { try await type("How does this feel now", into: composer) } }
            clear(composer)
            composer.resignFirstResponder()
        case .dictate:
            guard let voice = workspace.selectedScreen?.target.voice else { throw Failure.noComposer }
            try await measure { try await meter.measure("dictate-start") { voice.markRecordingRequested() } }
            try await measure { try await meter.measure("dictate-stop") {
                voice.markStopRequested()
                voice.markTranscriptionEnded()
            } }
        case .watch:
            let frames = try await recordedFrames()
            try await measure { try await meter.measure("watch", limit: .seconds(8)) { try await play(frames) } }
        case .watchType:
            let composer = try emptyComposer()
            composer.becomeFirstResponder()
            let frames = try await recordedFrames()
            try await measure { try await meter.measure("watch-type", limit: .seconds(8)) {
                async let playing: Void = play(frames)
                try await type(String(repeating: "How does this feel now ", count: 4), into: composer)
                try await playing
            } }
            clear(composer)
            composer.resignFirstResponder()
        case .history:
            for thread in journey.threads.dropFirst() + [journey.threads[0]] { try await scrollBack(in: thread) }
        }
    }

    private func type(_ text: String, into composer: UITextView) async throws {
        for character in text {
            composer.insertText(String(character))
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    private func emptyComposer() throws -> UITextView {
        guard let composer = composer() else { throw Failure.noComposer }
        guard !composer.hasText else { throw Failure.composerHasDraft }
        return composer
    }

    private func clear(_ composer: UITextView) {
        composer.selectAll(nil)
        composer.deleteBackward()
    }

    private func recordedFrames() async throws -> [PerfReplayFrame] {
        guard let recording = journey.recording else { throw Failure.noRecording }
        return try await PerfReplayFrame.load(PerfHarness.directory.appending(path: recording),
                                              targetThread: journey.threads[0], suffix: "-perf\(UUID().uuidString)")
    }

    private func play(_ frames: [PerfReplayFrame]) async throws {
        guard let client = workspace.selectedScreen?.target.gatewayClient else { throw Failure.notLoaded(journey.threads[0]) }
        try await PerfReplayFrame.play(frames, into: client)
    }

    private func scrollBack(in thread: String) async throws {
        if harness.isSidebarOpen { try await moveSidebar(open: false) }
        try await show(thread)
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let screen = workspace.selectedScreen else { throw Failure.notLoaded(thread) }
        let probe = try PerfScrollProbe(window: window) { screen.hasHistoryEdge(.older) }
        probe.returnToLatest()
        try await Task.sleep(for: .milliseconds(500))
        let finger = PerfFinger(window: window)
        let before = screen.presentedStream.items.count
        let x = window.bounds.midX
        try await measure { try await meter.measure("history", detail: String(thread.suffix(8)), limit: .seconds(3)) {
            let started = ContinuousClock.now
            probe.start()
            for _ in 0..<(journey.flicks ?? 14) {
                await finger.drag(from: CGPoint(x: x, y: 260), to: CGPoint(x: x, y: 640), seconds: 0.11)
                try await Task.sleep(for: .milliseconds(journey.flickPauseMs ?? 280))
            }
            try await Task.sleep(for: .milliseconds(1_200))
            let elapsed = (ContinuousClock.now - started) / .seconds(1)
            let report = probe.finish(thread: thread, arm: arm, seconds: elapsed, rowsBefore: before, rowsAfter: screen.presentedStream.items.count)
            print("PERF-SCROLL " + String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
        } }
    }

    private func moveSidebar(open: Bool) async throws {
        try await measure { try await meter.measure(open ? "drawer-open" : "drawer-close") { _ = try await harness.performSidebarOpen(open) } }
    }

    private func swipeSidebar(open: Bool) async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { throw Failure.noSwipe }
        let finger = PerfFinger(window: window)
        let start = CGPoint(x: window.bounds.width * (open ? 0.15 : 0.9), y: window.bounds.midY)
        let end = CGPoint(x: window.bounds.width * (open ? 0.55 : 0.5), y: window.bounds.midY)
        try await measure {
            let sample = try await meter.measure(open ? "swipe-open" : "swipe-close") {
                await finger.drag(from: start, to: end, seconds: 0.1)
                try await harness.sidebarRested(open: open)
            }
            guard sample.fingerGapMs != nil else { throw Failure.noSwipe }
            return sample
        }
    }

    private func address(_ thread: String) -> ConversationAddress {
        ConversationAddress(hostID: journey.host, threadID: thread)
    }

    private func load(_ address: ConversationAddress) async throws {
        guard await harness.loaded(address) else { throw Failure.notLoaded(address.threadID) }
    }

    private func composer() -> UITextView? {
        var pending = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow as UIView? }
        while let view = pending.popLast() {
            if let text = view as? UITextView, text.isEditable, !text.isHidden { return text }
            pending += view.subviews
        }
        return nil
    }

    private struct Line: Encodable {
        let round: Int
        let arm: String
        let sample: PerfMeter.Sample
    }

    private func measure(_ take: () async throws -> PerfMeter.Sample) async throws {
        let sample = try await take()
        guard sample.respondMs != nil else { throw Failure.drewNoFrame(sample.step) }
        let line = Line(round: round, arm: arm, sample: sample)
        print("PERF " + String(decoding: try JSONEncoder().encode(line), as: UTF8.self))
        fflush(stdout)
    }
}
#endif
