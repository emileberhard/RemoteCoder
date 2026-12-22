#if RC_PERF_HARNESS
import Darwin
import OSLog
import UIKit

@MainActor
final class PerfMeter {
    struct Sample: Encodable {
        let step: String
        let detail: String?
        let startSeconds: Double
        let endSeconds: Double
        let respondMs: Double?
        let contentMs: Double?
        let settleMs: Double
        let quiet: Bool
        let mainMegaInstructions: Double
        let mainMs: Double
        let processMegaInstructions: Double
        let processMs: Double
        let longestBlockMs: Double
        let frames: Int
        let hitchMs: Double
        let fingerGapMs: Double?
        let views: Int
        let layers: Int
        let footprintMB: Double
        let thermal: Int
        let lowPower: Bool
    }

    private struct Reading {
        var mainInstructions: UInt64 = 0
        var mainNanoseconds: UInt64 = 0
        var processInstructions: UInt64 = 0
        var processNanoseconds: UInt64 = 0
    }

    private struct ThreadCounts {
        var instructions: UInt64 = 0
        var cycles: UInt64 = 0
        var userTicks: UInt64 = 0
        var systemTicks: UInt64 = 0
    }

    private typealias ThreadCountsCall = @convention(c) (UInt32, UnsafeMutableRawPointer, Int) -> Int32
    private typealias ProcessUsageCall = @convention(c) (Int32, Int32, UnsafeMutableRawPointer) -> Int32

    private static let timeAndInstructions: UInt32 = 3
    private let threadCounts: ThreadCountsCall
    private let processUsage: ProcessUsageCall
    private let loop = PerfMainLoop()
    private var frameLink: UIUpdateLink?
    private var fingerGap: UInt64?
    private let signposter = OSSignposter(subsystem: "RemoteCoder", category: .pointsOfInterest)
    private let window: () -> UIWindow?

    init(window: @escaping () -> UIWindow?) {
        self.window = window
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
        guard let threadCounts = dlsym(everywhere, "thread_selfcounts"),
              let processUsage = dlsym(everywhere, "proc_pid_rusage") else {
            preconditionFailure("The performance counters are unavailable on this system")
        }
        self.threadCounts = unsafeBitCast(threadCounts, to: ThreadCountsCall.self)
        self.processUsage = unsafeBitCast(processUsage, to: ProcessUsageCall.self)
        loop.install()
    }

    func mark() {
        watchFrames()
        loop.stampNextFrame()
    }

    func markCommitted() { loop.stampNow() }

    func followedFinger(longestGap: UInt64) { fingerGap = longestGap }

    private func watchFrames() {
        guard frameLink == nil, let scene = window()?.windowScene else { return }
        let link = UIUpdateLink(windowScene: scene)
        link.addAction(to: .afterUpdateComplete) { [loop] _, info in loop.completedFrame(deadline: info.completionDeadlineTime) }
        link.isEnabled = true
        frameLink = link
    }

    func marked(limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while loop.stamp == nil {
            guard ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(5))) != nil else { return false }
        }
        return true
    }

    func measureLaunch(limit: Duration, until loaded: () async throws -> Void) async throws -> Sample {
        try await sample("launch", detail: nil, from: Reading(), startedAt: Self.processStart(), quiet: .milliseconds(700), limit: limit, act: loaded)
    }

    func measure(_ step: String, detail: String? = nil, quiet: Duration = .milliseconds(500), limit: Duration = .seconds(6),
                 act: () async throws -> Void) async throws -> Sample {
        watchFrames()
        _ = await loop.quiet(for: .milliseconds(300), limit: .seconds(4))
        fingerGap = nil
        let before = try reading()
        return try await sample(step, detail: detail, from: before, startedAt: loop.reset(), quiet: quiet, limit: limit, act: act)
    }

    func rest(_ duration: Duration, limit: Duration) async -> Bool { await loop.quiet(for: duration, limit: limit) }

    private func sample(_ step: String, detail: String?, from before: Reading, startedAt: UInt64, quiet: Duration, limit: Duration,
                        act: () async throws -> Void) async throws -> Sample {
        let interval = signposter.beginInterval("PerfStep", "\(step, privacy: .public) \(detail ?? "", privacy: .public)")
        try await act()
        let settled = await loop.quiet(for: quiet, limit: limit)
        signposter.endInterval("PerfStep", interval)
        let after = try reading()
        let ended = loop.lastBusyAt
        let blocks = loop.blocks
        let tree = Self.tree(window())
        return Sample(step: step, detail: detail, startSeconds: Double(startedAt) / 1e9, endSeconds: Double(ended) / 1e9,
            respondMs: loop.firstFrameAt.map { Self.milliseconds($0 - startedAt) }, contentMs: loop.stamp.map { Self.milliseconds($0 - startedAt) },
            settleMs: Self.milliseconds(ended - startedAt), quiet: settled,
            mainMegaInstructions: Double(after.mainInstructions - before.mainInstructions) / 1e6,
            mainMs: Self.milliseconds(after.mainNanoseconds - before.mainNanoseconds),
            processMegaInstructions: Double(after.processInstructions - before.processInstructions) / 1e6,
            processMs: Self.milliseconds(after.processNanoseconds - before.processNanoseconds),
            longestBlockMs: Self.milliseconds(blocks.max() ?? 0),
            frames: loop.frames, hitchMs: Self.milliseconds(loop.lateNanoseconds), fingerGapMs: fingerGap.map(Self.milliseconds),
            views: tree.views, layers: tree.layers,
            footprintMB: ProcessMetrics.megabytes(ProcessMetrics.footprint()) ?? 0,
            thermal: ProcessInfo.processInfo.thermalState.rawValue, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    private func reading() throws -> Reading {
        var thread = ThreadCounts()
        guard threadCounts(Self.timeAndInstructions, &thread, MemoryLayout<ThreadCounts>.size) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var usage = rusage_info_v4()
        guard processUsage(getpid(), RUSAGE_INFO_V4, &usage) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Reading(mainInstructions: thread.instructions, mainNanoseconds: MachTime.nanoseconds(thread.userTicks + thread.systemTicks),
            processInstructions: usage.ri_instructions, processNanoseconds: MachTime.nanoseconds(usage.ri_user_time + usage.ri_system_time))
    }

    private static func tree(_ window: UIWindow?) -> (views: Int, layers: Int) {
        guard let window else { return (0, 0) }
        var views = 0
        var layers = 0
        var pendingViews: [UIView] = [window]
        while let view = pendingViews.popLast() {
            views += 1
            pendingViews += view.subviews
        }
        var pendingLayers: [CALayer] = [window.layer]
        while let layer = pendingLayers.popLast() {
            layers += 1
            pendingLayers += layer.sublayers ?? []
        }
        return (views, layers)
    }

    private static func processStart() -> UInt64 {
        var request = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&request, 4, &process, &size, nil, 0) == 0 else { preconditionFailure("The process start time is unavailable") }
        let started = process.kp_proc.p_starttime
        let age = Date.now.timeIntervalSince1970 - Double(started.tv_sec) - Double(started.tv_usec) / 1e6
        return PerfMainLoop.now() - UInt64(max(0, age) * 1e9)
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> Double { (Double(nanoseconds) / 1e4).rounded() / 100 }
}

@MainActor
private final class PerfMainLoop {
    private(set) var stamp: UInt64?
    private(set) var firstFrameAt: UInt64?
    private(set) var frames = 0
    private(set) var lateNanoseconds: UInt64 = 0
    private(set) var blocks: [UInt64] = []
    private(set) var lastBusyAt = PerfMainLoop.now()
    private var busySince: UInt64?
    private var stampsNextFrame = false
    private static let noticeable: UInt64 = 4_000_000

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    func install() {
        for (activity, order) in [(CFRunLoopActivity.afterWaiting, CFIndex.min), (.beforeWaiting, CFIndex.max)] {
            let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [weak self] _, activity in
                MainActor.assumeIsolated { self?.observed(activity) }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    func reset() -> UInt64 {
        let now = Self.now()
        blocks.removeAll(keepingCapacity: true)
        busySince = now
        stamp = nil
        firstFrameAt = nil
        frames = 0
        lateNanoseconds = 0
        lastBusyAt = now
        return now
    }

    func stampNextFrame() { if stamp == nil { stampsNextFrame = true } }

    func stampNow() { if stamp == nil { stamp = Self.now() } }

    func quiet(for duration: Duration, limit: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        let required = duration.clampedNanoseconds
        while Self.now() - lastBusyAt < required {
            guard clock.now < deadline, (try? await clock.sleep(for: .milliseconds(50))) != nil else { return false }
        }
        return true
    }

    func completedFrame(deadline: TimeInterval) {
        let now = Self.now()
        let due = UInt64(deadline * 1e9)
        frames += 1
        if now > due { lateNanoseconds += now - due }
        if firstFrameAt == nil { firstFrameAt = now }
        guard stampsNextFrame else { return }
        stampsNextFrame = false
        stamp = now
    }

    private func observed(_ activity: CFRunLoopActivity) {
        let now = Self.now()
        guard activity == .beforeWaiting else {
            busySince = now
            return
        }
        if let busySince {
            let elapsed = now - busySince
            if elapsed >= Self.noticeable {
                blocks.append(elapsed)
                lastBusyAt = now
            }
        }
        busySince = nil
    }
}
#endif
