#if RC_PERF_HARNESS
import Darwin
import Foundation

@MainActor
struct PerfGraphTrace {
    private typealias Start = @convention(c) (UnsafeRawPointer?, UInt32) -> Void
    private typealias Stop = @convention(c) (UnsafeRawPointer?) -> Void

    private let stopTracing: Stop

    init(level: UInt32, prefix: URL) {
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
        guard let start = dlsym(everywhere, "AGGraphStartTracing"), let stop = dlsym(everywhere, "AGGraphStopTracing") else {
            preconditionFailure("AttributeGraph tracing is unavailable on this system")
        }
        stopTracing = unsafeBitCast(stop, to: Stop.self)
        setenv("AG_TRACE_FILE", prefix.path, 1)
        unsafeBitCast(start, to: Start.self)(nil, level)
    }

    func stop() { stopTracing(nil) }
}
#endif
