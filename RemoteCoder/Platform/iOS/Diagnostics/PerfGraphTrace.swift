#if RC_PERF_HARNESS
import Darwin
import Foundation

@MainActor
struct PerfGraphTrace {
    private typealias Start = @convention(c) (UnsafeRawPointer?, UInt32) -> Void
    private typealias Stop = @convention(c) (UnsafeRawPointer?) -> Void

    private let stopTracing: Stop

    init(level: UInt32, directory: URL) throws {
        let files = FileManager.default
        for earlier in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where earlier.pathExtension == "ag-trace" {
            try files.removeItem(at: earlier)
        }
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
        guard let start = dlsym(everywhere, "AGGraphStartTracing"), let stop = dlsym(everywhere, "AGGraphStopTracing") else {
            preconditionFailure("AttributeGraph tracing is unavailable on this system")
        }
        stopTracing = unsafeBitCast(stop, to: Stop.self)
        setenv("AG_TRACE_FILE", directory.appending(path: "graph").path, 1)
        unsafeBitCast(start, to: Start.self)(nil, level)
    }

    func stop() { stopTracing(nil) }
}
#endif
