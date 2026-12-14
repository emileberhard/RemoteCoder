import Foundation
import UniformTypeIdentifiers

@MainActor
extension DeferredImportFile {
    static func providedURL(_ provider: NSItemProvider) -> DeferredImportFile {
        .borrowed { try await provider.fileURL() }
    }

    static func providedFile(_ provider: NSItemProvider, type: UTType) -> DeferredImportFile {
        .inOwnDirectory { try await provider.copyFile(of: type) }
    }
}

@MainActor
extension NSItemProvider {
    fileprivate func fileURL() async throws -> URL {
        try await loaded { delivery in
            loadDataRepresentation(for: .fileURL) { data, error in
                if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                    delivery.yield(url)
                    delivery.finish()
                } else {
                    delivery.finish(throwing: error ?? CocoaError(.fileReadUnknown))
                }
            }
        }
    }

    fileprivate func copyFile(of type: UTType) async throws -> URL {
        let name = suggestedName
        return try await loaded { delivery in
            loadFileRepresentation(for: type) { url, _, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    var filename = name.flatMap { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("/") ? nil : $0 } ?? url.lastPathComponent
                    if let suffix = type.preferredFilenameExtension,
                       UTType(filenameExtension: (filename as NSString).pathExtension)?.conforms(to: type) != true {
                        filename += "." + suffix
                    }
                    let copy = try DeferredImportFile.scratchCopy(of: url, named: filename)
                    if case .terminated = delivery.yield(copy) { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
                    delivery.finish()
                } catch {
                    delivery.finish(throwing: error)
                }
            }
        }
    }

    func loaded<Value: Sendable>(_ start: (AsyncThrowingStream<Value, Error>.Continuation) -> Progress) async throws -> Value {
        let (values, delivery) = AsyncThrowingStream<Value, Error>.makeStream()
        let progress = start(delivery)
        delivery.onTermination = { if case .cancelled = $0 { progress.cancel() } }
        for try await value in values { return value }
        throw CancellationError()
    }
}
