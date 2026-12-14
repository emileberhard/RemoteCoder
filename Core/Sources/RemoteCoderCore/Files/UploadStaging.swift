import CryptoKit
import Foundation

/// Owns the local copies of picked files until the gateway has them. The
/// picker's security-scoped access ends with its callback, while an upload
/// may outlive the view, the scene, or the process, so the bytes are
/// snapshotted under `<directory>/<attachment id>/<name>` first.
struct UploadStaging: Sendable {
    let directory: URL

    struct StagedFile: Sendable, Equatable {
        let fileName: String
        let byteCount: Int64
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @concurrent
    func prepare(_ source: URL, id: UUID) async throws -> StagedFile {
        try stage(id: id) { target in try Self.copy(source, into: target) }
    }

    @concurrent
    func adopt(_ file: URL, id: UUID) async throws -> StagedFile {
        try stage(id: id) { target in
            if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return try Self.copy(file, into: target) }
            let destination = target.appending(path: file.lastPathComponent)
            do { try FileManager.default.moveItem(at: file, to: destination) }
            catch { throw Failure(message: "Could not prepare \(file.lastPathComponent): \(error.localizedDescription)") }
            return destination
        }
    }

    private func stage(id: UUID, placing place: (URL) throws -> URL) throws -> StagedFile {
        try Task.checkCancellation()
        let target = directory.appending(path: id.uuidString, directoryHint: .isDirectory)
        remove(id: id)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let file = try AgentImageFiles.readable(try place(target))
            let byteCount = Int64((try file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard byteCount > 0 else { throw Failure(message: "\(file.lastPathComponent) is empty.") }
            try Task.checkCancellation()
            return StagedFile(fileName: file.lastPathComponent, byteCount: byteCount)
        } catch {
            remove(id: id)
            throw error
        }
    }

    /// Snapshots `source` for upload. A folder arrives zipped, which is what
    /// the coordinator's upload snapshot produces, and is named accordingly.
    private static func copy(_ source: URL, into target: URL) throws -> URL {
        let hasScopedAccess = source.startAccessingSecurityScopedResource()
        defer { if hasScopedAccess { source.stopAccessingSecurityScopedResource() } }
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let destination = target.appending(path: isDirectory ? source.lastPathComponent + ".zip" : source.lastPathComponent)
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .forUploading, error: &coordinationError) { snapshot in
            do { try FileManager.default.copyItem(at: snapshot, to: destination) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError {
            throw Failure(message: "Could not copy \(source.lastPathComponent): \(error.localizedDescription)")
        }
        return destination
    }

    /// The staged copy, or nil once the attachment is on the host.
    func url(for attachment: ComposerFileAttachment) -> URL? {
        guard case .staged(let fileName) = attachment.placement else { return nil }
        return directory.appending(path: attachment.id.uuidString, directoryHint: .isDirectory).appending(path: fileName)
    }

    func remove(id: UUID) {
        try? FileManager.default.removeItem(at: directory.appending(path: id.uuidString, directoryHint: .isDirectory))
    }
}

extension UploadStaging {
    func putDictation(_ data: Data, fileName: String, id: UUID) throws -> StagedFile {
        try stage(id: id) { target in
            let file = target.appending(path: fileName)
            try data.write(to: file)
            return file
        }
    }

    func dictationURL(id: UUID, fileName: String) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory).appending(path: fileName)
    }
}

actor DictationStaging {
    static let shared = DictationStaging()
    static let maximumBytes = 100 * 1024 * 1024

    private var deletedHosts: [URL: Set<UUID>] = [:]

    static func root(in storage: HostStorage) -> URL {
        storage.directory(for: .device).appending(path: "dictation-upload-staging", directoryHint: .isDirectory)
    }

    struct Location: Sendable {
        let root: URL
        let hostID: UUID

        var staging: UploadStaging { UploadStaging(directory: root.appending(path: hostID.uuidString, directoryHint: .isDirectory)) }
    }

    enum Failure: LocalizedError, Equatable {
        case full
        case hostDeleted

        var errorDescription: String? {
            switch self {
            case .full: "Dictation audio storage is full."
            case .hostDeleted: "The recording’s host was deleted."
            }
        }
    }

    func adopt(_ data: Data, fileName: String, directOnly: Bool, in location: Location) throws -> ComposerDictationClip {
        guard deletedHosts[location.root]?.contains(location.hostID) != true else { throw Failure.hostDeleted }
        let manager = FileManager.default
        var used = 0
        if manager.fileExists(atPath: location.root.path) {
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
            var listingError: (any Error)?
            let files = manager.enumerator(at: location.root, includingPropertiesForKeys: keys, errorHandler: { _, error in
                listingError = error
                return false
            })
            guard let files else { throw Failure.full }
            for case let file as URL in files {
                let values = try file.resourceValues(forKeys: Set(keys))
                if values.isRegularFile == true { used += values.fileSize ?? Self.maximumBytes }
                guard used <= Self.maximumBytes - data.count else { throw Failure.full }
            }
            if let listingError { throw listingError }
        }
        guard data.count <= Self.maximumBytes - used else { throw Failure.full }
        let id = UUID()
        let staged = try location.staging.putDictation(data, fileName: fileName, id: id)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return .staged(id: id, fileName: staged.fileName, sha256: digest, directOnly: directOnly)
    }

    func discardDeletedHosts(_ ids: Set<UUID>, in root: URL) throws {
        try Task.checkCancellation()
        deletedHosts[root] = ids.isEmpty ? nil : ids
        for id in ids {
            try Task.checkCancellation()
            let directory = Location(root: root, hostID: id).staging.directory
            do { try FileManager.default.removeItem(at: directory) }
            catch CocoaError.fileNoSuchFile {}
        }
    }

    func reconcile(_ location: Location, retaining live: Set<UUID>) {
        let staging = location.staging
        guard let entries = try? FileManager.default.contentsOfDirectory(at: staging.directory, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            if let id = UUID(uuidString: entry.lastPathComponent), !live.contains(id) { staging.remove(id: id) }
        }
    }

    func release(_ ids: Set<UUID>, in location: Location) {
        for id in ids { location.staging.remove(id: id) }
    }
}
