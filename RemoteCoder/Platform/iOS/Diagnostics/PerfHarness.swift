import Foundation

#if RC_PERF_HARNESS
import OSLog
import os
import QuartzCore
import Darwin
import UIKit
import SwiftUI

/// Measurement harness for performance passes. The Mac drives it through
/// `dev-tools/perf-sim`: it writes one JSON command into
/// `Library/Caches/perf/command.json` and posts the Darwin notification
/// `com.remotecoder.perf.command`. Results are appended to
/// `Library/Caches/perf/results.jsonl`.
@MainActor
final class PerfHarness {
    static let shared = PerfHarness()

    nonisolated static let commandNotification = "com.remotecoder.perf.command"
    nonisolated static let signposter = OSSignposter(subsystem: "RemoteCoder", category: .pointsOfInterest)

    private let logger = Logger(subsystem: "RemoteCoder", category: "PerfHarness")
    private weak var workspace: ChatWorkspaceModel?
    private var window: MeasurementWindow?
    private var windowTask: Task<Void, Never>?
    private var stagedReplay: StagedReplay?
    private var replayCounter = 0
    private var offlineRun: PerformanceReplayRun?
    private var fixtureControlConsumed = false
    private weak var drawer: PerformanceReplayDrawerView?
    private var journeyTask: Task<Void, Never>?
    private var touchCapture: PerformanceReplayTouchCapture?
    private var switchInterval: OSSignpostIntervalState?
    private var switchAddress: ConversationAddress?
    private var appearedAddress: ConversationAddress?
    private var lastCommandID: String?
    private var journeyRun: PerfJourneyRun?

    private struct StagedReplay {
        let address: ConversationAddress
        let frames: [PerfReplayFrame]
    }

    static var directory: URL {
        URL.cachesDirectory.appending(path: "perf", directoryHint: .isDirectory)
    }

    static func labHostStore(defaults: UserDefaults) -> HostStore {
        do {
            let data = try Data(contentsOf: directory.appending(path: "lab-config.json"))
            let host = try JSONDecoder().decode(GatewayHostConfiguration.self, from: data)
            guard host.isValid else { preconditionFailure("Invalid performance lab host") }
            let store = HostStore(hosts: [host], activeHostID: host.id, defaults: defaults,
                credentials: PerformanceReplayCredentials())
            if let error = store.errorMessage { preconditionFailure(error) }
            return store
        } catch {
            preconditionFailure("Performance lab configuration failed: \(error)")
        }
    }

    func start(workspace: ChatWorkspaceModel) {
        guard self.workspace == nil else { return }
        self.workspace = workspace
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in Task { @MainActor in PerfHarness.shared.receiveCommand() } },
            Self.commandNotification as CFString, nil, .deliverImmediately
        )
        UIApplication.shared.isIdleTimerDisabled = true
        logger.notice("perf harness ready directory=\(Self.directory.path)")
        if let journey = PerfJourney.requested {
            let run = PerfJourneyRun(journey, harness: self, workspace: workspace)
            journeyRun = run
            Task { await run.run() }
        }
    }

    private func receiveCommand() {
        let url = Self.directory.appending(path: "command.json")
        guard let data = try? Data(contentsOf: url),
              let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = command["cmd"] as? String else {
            logger.error("perf command unreadable")
            return
        }
        let id = command["id"] as? String ?? UUID().uuidString
        guard id != lastCommandID else {
            logger.error("perf command repeated id=\(id) cmd=\(name)")
            return
        }
        lastCommandID = id
        logger.notice("perf command id=\(id) cmd=\(name)")
        switch name {
        case "touch-begin":
            guard offlineRun != nil, touchCapture == nil, let window = drawer?.window, let record = command["record"] as? Bool else {
                writeResult(["cmd": name, "id": id, "error": "requires an idle offline drawer and recording mode"])
                return
            }
            let capture = PerformanceReplayTouchCapture(window: window, record: record)
            touchCapture = capture
            Task {
                do {
                    try await capture.begin(window: window)
                    writeResult(["cmd": name, "id": id])
                } catch {
                    await capture.cancel()
                    touchCapture = nil
                    writeResult(["cmd": name, "id": id, "error": String(describing: error)])
                }
            }
        case "touch-end":
            guard let capture = touchCapture else {
                writeResult(["cmd": name, "id": id, "error": "no touch capture"])
                return
            }
            Task {
                defer { touchCapture = nil }
                do {
                    try await capture.finish()
                    writeResult(["cmd": name, "id": id])
                } catch {
                    await capture.cancel()
                    writeResult(["cmd": name, "id": id, "error": String(describing: error)])
                }
            }
        case "touch-clear":
            Task {
                await touchCapture?.cancel()
                touchCapture = nil
                do {
                    try PerformanceReplayTouchCapture.clear()
                    writeResult(["cmd": name, "id": id])
                } catch { writeResult(["cmd": name, "id": id, "error": String(describing: error)]) }
            }
        case "begin":
            begin(label: command["label"] as? String ?? "unnamed", commandID: id)
            writeResult(["cmd": "begin", "id": id])
        case "end":
            guard let window else {
                writeResult(["cmd": "end", "id": id, "error": "no open window"])
                return
            }
            windowTask?.cancel()
            finish(window, resultID: id, extra: [:])
        case "open":
            open(address(command), commandID: id)
        case "measure-open":
            measureOpen(
                address(command),
                tail: command["tail"] as? Double ?? 2,
                label: command["label"] as? String ?? "open",
                commandID: id
            )
        case "status":
            writeResult(["cmd": "status", "id": id, "status": status()])
        case "sidebar":
            setSidebarOpen(command["open"] as? Bool, commandID: id)
        case "drawer-drag":
            dragDrawer(command, commandID: id)
        case "drawer-journey":
            drawerJourney(command, commandID: id)
        case "select-row":
            selectRow(address(command), commandID: id)
        case "drawer-switch":
            switchFromClosedDrawer(address(command), commandID: id)
        case "drawer-layers":
            writeResult(drawerLayers(commandID: id))
        case "scroll":
            guard let model = workspace?.selectedScreen,
                  let index = command["message"] as? Int, model.messages.indices.contains(index) else {
                writeResult(["cmd": "scroll", "id": id, "error": "message index is unavailable"])
                return
            }
            let rowID = ChatStreamItem.message(model.messages[index]).id
            model.requestTranscriptRow(rowID, anchor: .center, motion: .animated)
            writeResult(["cmd": "scroll", "id": id, "row": rowID])
        case "scroll-loop":
            scrollLoop(command, commandID: id)
        case "record-start":
            PerfFrameRecorder.shared.start()
            writeResult(["cmd": "record-start", "id": id])
        case "record-stop":
            let file = command["file"] as? String ?? "recording.jsonl"
            switch PerfFrameRecorder.shared.stop(writingTo: Self.directory.appending(path: file)) {
            case .success(let count): writeResult(["cmd": "record-stop", "id": id, "frames": count, "file": file])
            case .failure(let error): writeResult(["cmd": "record-stop", "id": id, "error": String(describing: error)])
            }
        case "load":
            load(file: command["file"] as? String ?? "recording.jsonl", commandID: id)
        case "replay":
            replay(
                speed: command["speed"] as? Double ?? 1,
                tail: command["tail"] as? Double ?? 2,
                label: command["label"] as? String ?? "replay",
                commandID: id
            )
        case "scenario-load":
            windowTask?.cancel()
            windowTask = Task {
                do {
                    guard offlineRun == nil else { throw PerformanceReplayScenario.Failure.invalidScenario("fresh-launch before loading another scenario") }
                    offlineRun = try await PerformanceReplayRun.prepare(Self.directory.appending(path: "scenario.json"), workspace: workspaceForReplay())
                    writeResult(["cmd": name, "id": id])
                } catch { writeResult(["cmd": name, "id": id, "error": String(describing: error)]) }
            }
        case "scenario-run":
            guard let offlineRun else { writeResult(["cmd": name, "id": id, "error": "no scenario loaded"]); return }
            windowTask = Task {
                do {
                    var report = try await offlineRun.run()
                    report["cmd"] = "window"
                    report["id"] = id
                    writeResult(report)
                } catch { writeResult(["cmd": "window", "id": id, "error": String(describing: error)]) }
            }
        case "scenario-stop":
            guard let run = offlineRun else {
                writeResult(["cmd": name, "id": id, "error": "no scenario loaded"])
                return
            }
            let previousWindow = windowTask
            let previousJourney = journeyTask
            previousWindow?.cancel()
            previousJourney?.cancel()
            window?.cancel()
            window = nil
            windowTask = Task {
                await previousWindow?.value
                await previousJourney?.value
                guard !Task.isCancelled else { return }
                cancelRowSelection()
                let failures = await run.stop()
                offlineRun = nil
                writeResult(failures.isEmpty ? ["cmd": name, "id": id, "stopped": true]
                    : ["cmd": name, "id": id, "error": failures.joined(separator: "; ")])
            }
        case "fixture-footprint":
            windowTask?.cancel()
            windowTask = Task {
                do {
                    guard offlineRun == nil, !fixtureControlConsumed, AppStorageScope.isOfflineReplay,
                          try workspaceForReplay().settings.hosts.isEmpty,
                          let rawMode = command["mode"] as? String,
                          let mode = PerformanceReplayFixtureControl.Mode(rawValue: rawMode) else {
                        throw PerformanceReplayScenario.Failure.invalidScenario("fixture control requires a fresh offline process and explicit mode")
                    }
                    fixtureControlConsumed = true
                    var report = try await PerformanceReplayFixtureControl.run(
                        Self.directory.appending(path: "scenario.json"), mode: mode)
                    report["cmd"] = name
                    report["id"] = id
                    writeResult(report)
                } catch { writeResult(["cmd": name, "id": id, "error": String(describing: error)]) }
            }
        case "calibration-run":
            guard let host = (command["host"] as? String).flatMap(UUID.init(uuidString:)),
                  let threads = command["threads"] as? [String] else {
                writeResult(["cmd": name, "id": id, "error": "missing live host or threads"])
                return
            }
            windowTask = Task {
                do {
                    var report = try await PerformanceReplayRun.calibrate(Self.directory.appending(path: "scenario.json"),
                        workspace: workspaceForReplay(), hostID: host, threads: threads)
                    report["cmd"] = "window"
                    report["id"] = id
                    writeResult(report)
                } catch { writeResult(["cmd": "window", "id": id, "error": String(describing: error)]) }
            }
        default:
            writeResult(["cmd": name, "id": id, "error": "unknown command"])
        }
    }

    private func workspaceForReplay() throws -> ChatWorkspaceModel {
        guard let workspace else { throw PerformanceReplayScenario.Failure.invalidScenario("workspace unavailable") }
        return workspace
    }

    func installDrawer(_ view: PerformanceReplayDrawerView) {
        if let drawer, drawer !== view { journeyTask?.cancel() }
        drawer = view
    }

    func removeDrawer(_ view: PerformanceReplayDrawerView) {
        guard drawer === view else { return }
        journeyTask?.cancel()
        drawer = nil
    }

    private enum JourneyFailure: Error {
        case unavailableDrawer, unavailableWindow, invalidSelection, timedOut
    }

    func willSelectRow(_ address: ConversationAddress) {
        touchCapture?.mark("select")
        if let switchInterval { Self.signposter.endInterval("ConversationSwitch", switchInterval, "superseded") }
        switchAddress = address
        appearedAddress = nil
        switchInterval = Self.signposter.beginInterval("ConversationSwitch", id: Self.signposter.makeSignpostID())
    }

    func cancelRowSelection() {
        if let switchInterval { Self.signposter.endInterval("ConversationSwitch", switchInterval, "cancelled") }
        switchInterval = nil
        switchAddress = nil
    }

    func transcriptTurned() { journeyRun?.meter.markCommitted() }

    func transcriptAppeared(host: UUID, thread: String) {
        journeyRun?.meter.mark()
        let address = ConversationAddress(hostID: host, threadID: thread)
        guard switchAddress == address, let switchInterval else { return }
        Self.signposter.endInterval("ConversationSwitch", switchInterval, "first-content-callback")
        self.switchInterval = nil
        switchAddress = nil
        appearedAddress = address
        touchCapture?.mark("content")
    }

    private func runJourney(_ name: String, id: String,
                            operation: @escaping @MainActor () async throws -> [String: Any]) {
        let previous = journeyTask
        previous?.cancel()
        journeyTask = Task {
            await previous?.value
            let drawer = self.drawer
            do {
                try Task.checkCancellation()
                var result = try await operation()
                result["cmd"] = name
                result["id"] = id
                result["input"] = "production-callbacks"
                writeResult(result)
            } catch {
                drawer?.cancel()
                drawer?.reset()
                writeResult(["cmd": name, "id": id, "error": String(describing: error)])
            }
        }
    }

    private func dragDrawer(_ command: [String: Any], commandID: String) {
        guard let travel = command["travel"] as? Double, travel.isFinite, (-1...1).contains(travel),
              let seconds = command["seconds"] as? Double, seconds.isFinite, (0.05...5).contains(seconds),
              let velocity = command["velocity"] as? Double, velocity.isFinite, (-20...20).contains(velocity) else {
            writeResult(["cmd": "drawer-drag", "id": commandID, "error": "provide travel -1...1, seconds 0.05...5 and velocity -20...20 in drawer widths per second"])
            return
        }
        runJourney("drawer-drag", id: commandID) {
            try await self.performDrag(travel: travel, seconds: seconds, velocity: velocity)
        }
    }

    private func drawerJourney(_ command: [String: Any], commandID: String) {
        guard let hostID = (command["host"] as? String).flatMap(UUID.init(uuidString:)),
              let threads = command["threads"] as? [String], !threads.isEmpty else {
            writeResult(["cmd": "drawer-journey", "id": commandID, "error": "provide host and threads"])
            return
        }
        runJourney("drawer-journey", id: commandID) {
            let pause = Duration.milliseconds(800)
            var steps = [try await self.performDrag(travel: 0.8, seconds: 0.25, velocity: 2)]
            try await Task.sleep(for: pause)
            steps.append(try await self.performDrag(travel: -0.8, seconds: 0.25, velocity: -2))
            for thread in threads {
                try await Task.sleep(for: pause)
                steps.append(try await self.performDrag(travel: 0.8, seconds: 0.25, velocity: 2))
                try await Task.sleep(for: pause)
                steps.append(try await self.performRowSelection(ConversationAddress(hostID: hostID, threadID: thread)))
            }
            return ["steps": steps]
        }
    }

    private func performDrag(travel: Double, seconds: Double, velocity: Double) async throws -> [String: Any] {
        guard let view = drawer, view.window != nil, view.motion.restingOpen != nil else {
            throw JourneyFailure.unavailableDrawer
        }
        let initial = view.motion.progress
        view.begin(view)
        let clock = ContinuousClock()
        let start = clock.now
        let steps = Int(ceil(seconds * 120))
        var maximumLateness = 0.0
        var step = 1
        var delivered = 0
        while step <= steps {
            let deadline = start + .seconds(seconds * Double(step) / Double(steps))
            try await clock.sleep(until: deadline)
            try Task.checkCancellation()
            guard drawer === view, view.window != nil else { throw JourneyFailure.unavailableDrawer }
            maximumLateness = max(maximumLateness, deadline.duration(to: clock.now) / .milliseconds(1))
            let fraction = min(1, start.duration(to: clock.now) / .seconds(seconds))
            view.track(CGFloat(travel * fraction))
            delivered += 1
            step = max(step + 1, Int(floor(fraction * Double(steps))) + 1)
        }
        HapticService.shared.signposter.emitEvent("drawer-gesture-end")
        view.end(CGFloat(velocity))
        let deadline = clock.now + .seconds(3)
        while view.motion.restingOpen == nil {
            guard clock.now < deadline else { throw JourneyFailure.timedOut }
            try await Task.sleep(for: .milliseconds(16))
        }
        return ["before": initial, "after": view.motion.progress, "travel": travel,
                "seconds": seconds, "velocity": velocity, "samples": delivered, "skippedSamples": steps - delivered,
                "maximumInputLatenessMs": maximumLateness]
    }

    private func selectRow(_ address: ConversationAddress?, commandID: String) {
        runJourney("select-row", id: commandID) {
            guard let address else { throw JourneyFailure.invalidSelection }
            return try await self.performRowSelection(address)
        }
    }

    private func switchFromClosedDrawer(_ address: ConversationAddress?, commandID: String) {
        runJourney("drawer-switch", id: commandID) {
            guard let address, let drawer = self.drawer, drawer.motion.restingOpen != nil,
                  drawer.motion.progress == 0 else { throw JourneyFailure.unavailableDrawer }
            let interval = Self.signposter.beginInterval("DrawerSwitchJourney", id: Self.signposter.makeSignpostID())
            defer { Self.signposter.endInterval("DrawerSwitchJourney", interval) }
            _ = try await self.performSidebarOpen(true)
            return try await self.performRowSelection(address)
        }
    }

    func performRowSelection(_ address: ConversationAddress) async throws -> [String: Any] {
        guard let window = workspace?.keyWindow, let commands = window.performanceSidebar, commands.isOpen() else {
            throw JourneyFailure.unavailableWindow
        }
        guard !isOpen(address) else { throw JourneyFailure.invalidSelection }
        let cached = workspace?.model(for: address.hostID)?.recentPresentation(threadID: address.threadID) != nil
        defer { cancelRowSelection() }
        let outcome = commands.select(address)
        guard outcome == .changed else { throw JourneyFailure.invalidSelection }
        let deadline = ContinuousClock.now + .seconds(30)
        while !hasLoaded(address) || appearedAddress != address || !sidebarRests(open: commands.isPersistent, in: window) {
            guard ContinuousClock.now < deadline else { throw JourneyFailure.timedOut }
            try await Task.sleep(for: .milliseconds(16))
        }
        return ["host": address.hostID.uuidString, "thread": address.threadID, "recentPresentationHit": cached,
                "loaded": true, "drawerClosed": !commands.isPersistent]
    }

    func performNewChat(on host: UUID) async throws {
        guard let window = workspace?.keyWindow, let commands = window.performanceSidebar, commands.isOpen() else {
            throw JourneyFailure.unavailableWindow
        }
        commands.startNewChat(host)
        let deadline = ContinuousClock.now + .seconds(3)
        while window.selectedScreen?.hostID != host || window.selectedScreen?.shownNewChatDraft == nil
            || !sidebarRests(open: commands.isPersistent, in: window) {
            guard ContinuousClock.now < deadline else { throw JourneyFailure.timedOut }
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    var isSidebarOpen: Bool { workspace?.keyWindow.performanceSidebar?.isOpen() == true }

    private func sidebarRests(open: Bool, in window: ChatWindowModel) -> Bool {
        window.performanceSidebar?.isOpen() == open && window.isHistoryDrawerOpen == open && drawer.map { $0.motion.restingOpen != nil } ?? true
    }

    private func drawerLayers(commandID: String) -> [String: Any] {
        guard window == nil, let drawer, drawer.motion.restingOpen != nil, let window = drawer.window else {
            return ["cmd": "drawer-layers", "id": commandID, "error": "requires an attached resting drawer outside a measurement window"]
        }
        var pending: [(CALayer, Int?)] = [(window.layer, nil)]
        var layers: [[String: Any]] = []
        while layers.count < 512, let (layer, parent) = pending.popLast() {
            let index = layers.count
            var row: [String: Any] = [
                "class": String(describing: type(of: layer)), "parent": parent.map { $0 as Any } ?? NSNull(),
                "bounds": [layer.bounds.minX, layer.bounds.minY, layer.bounds.width, layer.bounds.height],
                "position": [layer.position.x, layer.position.y], "cornerRadius": layer.cornerRadius,
                "cornerCurve": layer.cornerCurve.rawValue, "masksToBounds": layer.masksToBounds,
                "shouldRasterize": layer.shouldRasterize, "hasMask": layer.mask != nil,
            ]
            if let mask = layer.mask {
                row["mask"] = ["class": String(describing: type(of: mask)),
                    "bounds": [mask.bounds.minX, mask.bounds.minY, mask.bounds.width, mask.bounds.height],
                    "cornerRadius": mask.cornerRadius]
            }
            layers.append(row)
            pending.append(contentsOf: (layer.sublayers ?? []).reversed().map { ($0, index) })
        }
        return ["cmd": "drawer-layers", "id": commandID, "layers": layers, "truncated": !pending.isEmpty,
                "progress": drawer.motion.progress,
                "windowBounds": [window.bounds.width, window.bounds.height],
                "safeArea": [window.safeAreaInsets.top, window.safeAreaInsets.bottom]]
    }

    private func status() -> [String: Any] {
        guard let workspace else { return [:] }
        let model = workspace.selectedScreen
        if let model { model.transcriptReadingPosition.capture(scope: model.transcriptSurfaceID) }
        let reading = model?.transcriptReadingPosition
        return [
            "hosts": workspace.settings.hosts.map { ["id": $0.id.uuidString, "name": $0.name] },
            "selectedHost": model?.hostID.uuidString ?? NSNull(),
            "selectedThread": model?.openThreadID ?? NSNull(),
            "messageCount": model.map { $0.messages.count as Any } ?? NSNull(),
            "readingRow": reading?.anchor?.rowID ?? NSNull(),
            "readingOffset": reading?.anchor.map { $0.rowOffset as Any } ?? NSNull(),
            "gauges": PerfBuild.gauges,
            "footprintMB": ProcessMetrics.megabytes(ProcessMetrics.footprint()).map { $0 as Any } ?? NSNull(),
        ]
    }

    private func address(_ command: [String: Any]) -> ConversationAddress? {
        guard let hostID = (command["host"] as? String).flatMap(UUID.init(uuidString:)),
              let thread = command["thread"] as? String else { return nil }
        return ConversationAddress(hostID: hostID, threadID: thread)
    }

    private func open(_ address: ConversationAddress?, commandID: String) {
        guard let workspace, let address else {
            writeResult(["cmd": "open", "id": commandID, "error": "missing host or thread"])
            return
        }
        workspace.selectConversation(at: address)
        Task {
            guard await loaded(address) else {
                writeResult(["cmd": "open", "id": commandID, "error": "the transcript did not load"])
                return
            }
            writeResult(["cmd": "open", "id": commandID])
        }
    }

    private func setSidebarOpen(_ requested: Bool?, commandID: String) {
        runJourney("sidebar", id: commandID) {
            guard let requested else { throw JourneyFailure.unavailableWindow }
            return try await self.performSidebarOpen(requested)
        }
    }

    func performSidebarOpen(_ requested: Bool) async throws -> [String: Any] {
        guard let window = workspace?.keyWindow else { throw JourneyFailure.unavailableWindow }
        let deadline = ContinuousClock.now + .seconds(3)
        while window.performanceSidebar == nil {
            guard ContinuousClock.now < deadline else { throw JourneyFailure.timedOut }
            try await Task.sleep(for: .milliseconds(16))
        }
        guard let commands = window.performanceSidebar else { throw JourneyFailure.unavailableWindow }
        let previous = commands.isOpen()
        if previous != requested { commands.toggle() }
        try await sidebarRested(open: requested)
        return ["before": previous, "after": requested]
    }

    func outdateSidebar() { workspace?.keyWindow.performanceSidebar?.outdateList() }

    func sidebarRested(open: Bool) async throws {
        guard let window = workspace?.keyWindow else { throw JourneyFailure.unavailableWindow }
        let deadline = ContinuousClock.now + .seconds(3)
        while !sidebarRests(open: open, in: window) {
            guard ContinuousClock.now < deadline else { throw JourneyFailure.timedOut }
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    func drawerFollowedFinger(longestGap: UInt64) { journeyRun?.meter.followedFinger(longestGap: longestGap) }

    private func measureOpen(_ address: ConversationAddress?, tail: Double, label: String, commandID: String) {
        guard let workspace, let address else {
            writeResult(["cmd": "measure-open", "id": commandID, "error": "missing host or thread"])
            return
        }
        guard !isOpen(address) else {
            writeResult(["cmd": "measure-open", "id": commandID, "error": "the conversation is already open"])
            return
        }
        let listed = workspace.model(for: address.hostID)?.conversationList.threads.contains { $0.id == address.threadID } ?? false
        begin(label: label, commandID: commandID)
        let selected = ContinuousClock.now
        workspace.selectConversation(at: address)
        windowTask = Task {
            guard await loaded(address) else {
                guard !Task.isCancelled else { return }
                abandonWindow(commandID: commandID, error: "the transcript did not load")
                return
            }
            let loadedMs = selected.duration(to: .now) / .milliseconds(1)
            guard (try? await Task.sleep(for: .seconds(tail))) != nil else { return }
            endWindow(commandID: commandID, extra: ["loadedMs": loadedMs, "listed": listed, "thread": address.threadID])
        }
    }

    func loaded(_ address: ConversationAddress) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while !hasLoaded(address) {
            guard ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(16))) != nil else { return false }
        }
        return true
    }

    private func isOpen(_ address: ConversationAddress) -> Bool {
        guard let model = workspace?.selectedScreen, model.hostID == address.hostID else { return false }
        return model.openThreadID == address.threadID
    }

    private func hasLoaded(_ address: ConversationAddress) -> Bool {
        guard isOpen(address), let model = workspace?.selectedScreen else { return false }
        return model.loadingTranscriptID == nil && model.alert?.message == nil && !model.messages.isEmpty
    }

    private func scrollLoop(_ command: [String: Any], commandID: String) {
        guard let workspace, let model = workspace.selectedScreen, let threadID = model.openThreadID,
              model.loadingTranscriptID == nil, model.alert?.message == nil,
              let indices = command["messages"] as? [Int], (1...60).contains(indices.count),
              indices.allSatisfy({ model.messages.indices.contains($0) }) else {
            writeResult(["cmd": "scroll-loop", "id": commandID, "error": "provide 1–60 available message indices"])
            return
        }
        let rowIDs = indices.map { ChatStreamItem.message(model.messages[$0]).id }
        begin(label: command["label"] as? String ?? "scroll-loop", commandID: commandID)
        windowTask = Task {
            for rowID in rowIDs {
                guard !Task.isCancelled, workspace.selectedScreen === model, model.openThreadID == threadID else {
                    abandonWindow(commandID: commandID, error: "the conversation changed")
                    return
                }
                model.requestTranscriptRow(rowID, anchor: .center, motion: .animated)
                guard (try? await Task.sleep(for: .milliseconds(1_500))) != nil else { return }
            }
            guard !Task.isCancelled, workspace.selectedScreen === model, model.openThreadID == threadID else {
                abandonWindow(commandID: commandID, error: "the conversation changed")
                return
            }
            endWindow(commandID: commandID, extra: ["scrollSteps": rowIDs.count, "thread": threadID])
        }
    }

    // MARK: Measurement windows

    private func begin(label: String, commandID: String) {
        windowTask?.cancel()
        window?.cancel()
        window = MeasurementWindow(label: label, commandID: commandID)
        logger.notice("perf window begin label=\(label)")
    }

    /// Ends a command's window only if no newer window replaced it.
    private func endWindow(commandID: String, extra: [String: Any]) {
        guard let window, window.commandID == commandID else { return }
        finish(window, resultID: commandID, extra: extra)
    }

    private func abandonWindow(commandID: String, error: String) {
        guard let window, window.commandID == commandID else { return }
        window.cancel()
        self.window = nil
        writeResult(["cmd": "window", "id": commandID, "error": error])
    }

    private func finish(_ window: MeasurementWindow, resultID: String, extra: [String: Any]) {
        self.window = nil
        var result = window.finish()
        result["id"] = resultID
        result["disabled"] = PerfBuild.disabled.sorted()
        result.merge(extra) { _, new in new }
        writeResult(result)
    }

    private func writeResult(_ result: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
        let url = Self.directory.appending(path: "results.jsonl")
        do {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data + Data("\n".utf8))
            } else {
                try (data + Data("\n".utf8)).write(to: url)
            }
        } catch {
            logger.error("perf result not written: \(error.localizedDescription)")
        }
        logger.notice("perf result \(String(decoding: data, as: UTF8.self))")
    }

    // MARK: Replay

    private func load(file: String, commandID: String) {
        guard let model = workspace?.selectedScreen,
              let target = model.openThreadID else {
            writeResult(["cmd": "load", "id": commandID, "error": "no open conversation"])
            return
        }
        stagedReplay = nil
        replayCounter += 1
        let generation = replayCounter
        let suffix = "-perf\(Int(Date().timeIntervalSince1970))\(generation)"
        Task {
            do {
                let frames = try await PerfReplayFrame.load(Self.directory.appending(path: file), targetThread: target, suffix: suffix)
                guard generation == replayCounter else { return }
                guard frames.isEmpty == false else {
                    writeResult(["cmd": "load", "id": commandID, "error": "no frames for a turn"])
                    return
                }
                stagedReplay = StagedReplay(address: ConversationAddress(hostID: model.hostID, threadID: target), frames: frames)
                writeResult(["cmd": "load", "id": commandID, "frames": frames.count, "thread": target])
            } catch {
                writeResult(["cmd": "load", "id": commandID, "error": String(describing: error)])
            }
        }
    }

    private func replay(speed: Double, tail: Double, label: String, commandID: String) {
        guard let model = workspace?.selectedScreen,
              let target = model.openThreadID else {
            writeResult(["cmd": "replay", "id": commandID, "error": "no open conversation"])
            return
        }
        guard let staged = stagedReplay, staged.address == ConversationAddress(hostID: model.hostID, threadID: target) else {
            writeResult(["cmd": "replay", "id": commandID, "error": "no recording loaded for the open conversation"])
            return
        }
        stagedReplay = nil
        let frames = staged.frames
        let client = model.target.gatewayClient
        begin(label: label, commandID: commandID)
        windowTask = Task.detached(priority: .userInitiated) {
            let start = ContinuousClock.now
            let bytes = frames.reduce(0) { $0 + $1.text.utf8.count }
            do { try await PerfReplayFrame.play(frames, into: client, speed: speed) } catch { return }
            let streamed = start.duration(to: .now)
            try? await Task.sleep(for: .seconds(tail))
            await MainActor.run {
                PerfHarness.shared.endWindow(commandID: commandID, extra: [
                    "replayFrames": frames.count, "bytes": bytes, "speed": speed,
                    "streamSeconds": Double(streamed.components.seconds) + Double(streamed.components.attoseconds) / 1e18,
                    "thread": target,
                ])
            }
        }
    }
}

@MainActor
private final class MeasurementWindow: NSObject {
    let label: String
    let commandID: String
    private var sampler: Task<Void, Never>?
    private var activeThroughout = UIApplication.shared.applicationState == .active
    private var conservedEnergy = AppEnergyPolicy.current.conservesEnergy
    private var peakFootprint: UInt64?
    private let startFootprint: UInt64?
    private let startProcessCPU: Double?
    private let startMainCPU: Double?
    private let started = ContinuousClock.now
    private let startedAt = Date.now
    private let startCounters = PerfBuild.counters
    private let signpostState: OSSignpostIntervalState

    init(label: String, commandID: String) {
        self.label = label
        self.commandID = commandID
        startFootprint = ProcessMetrics.footprint()
        peakFootprint = startFootprint
        startProcessCPU = ProcessMetrics.processCPUSeconds()
        startMainCPU = ProcessMetrics.mainThreadCPUSeconds()
        signpostState = PerfHarness.signposter.beginInterval("PerfWindow", id: PerfHarness.signposter.makeSignpostID(), "\(label, privacy: .public)")
        super.init()
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                peakFootprint = peakFootprint.flatMap { peak in ProcessMetrics.footprint().map { max(peak, $0) } }
                conservedEnergy = conservedEnergy || AppEnergyPolicy.current.conservesEnergy
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(resignedActive(_:)),
            name: UIApplication.willResignActiveNotification, object: nil)
    }

    @objc private func resignedActive(_ notification: Notification) {
        activeThroughout = false
    }

    func cancel() {
        NotificationCenter.default.removeObserver(self)
        sampler?.cancel()
        sampler = nil
        PerfHarness.signposter.endInterval("PerfWindow", signpostState)
    }

    func finish() -> [String: Any] {
        cancel()
        conservedEnergy = conservedEnergy || AppEnergyPolicy.current.conservesEnergy
        let elapsed = started.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let footprint = ProcessMetrics.footprint()
        let peak = peakFootprint.flatMap { peak in footprint.map { max(peak, $0) } }
        return [
            "cmd": "window", "id": commandID, "label": label,
            "seconds": seconds,
            "startedAt": startedAt.timeIntervalSince1970,
            "endedAt": Date.now.timeIntervalSince1970,
            "activeThroughout": activeThroughout,
            "conservedEnergy": conservedEnergy,
            "processCPUms": ProcessMetrics.cpuMilliseconds(from: startProcessCPU, to: ProcessMetrics.processCPUSeconds()).map { $0 as Any } ?? NSNull(),
            "mainThreadCPUms": ProcessMetrics.cpuMilliseconds(from: startMainCPU, to: ProcessMetrics.mainThreadCPUSeconds()).map { $0 as Any } ?? NSNull(),
            "footprintStartMB": ProcessMetrics.megabytes(startFootprint).map { $0 as Any } ?? NSNull(),
            "footprintEndMB": ProcessMetrics.megabytes(footprint).map { $0 as Any } ?? NSNull(),
            "footprintPeakMB": ProcessMetrics.megabytes(peak).map { $0 as Any } ?? NSNull(),
            "counts": PerfBuild.counters.reduce(into: [String: Int]()) { $0[$1.key] = $1.value - startCounters[$1.key, default: 0] },
            "thermalState": ProcessInfo.processInfo.thermalState.rawValue,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
        ]
    }
}
#endif
