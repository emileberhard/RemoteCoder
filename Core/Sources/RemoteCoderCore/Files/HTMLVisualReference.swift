import CryptoKit
import Foundation

struct HTMLVisualReference: Hashable, Sendable {
    let url: URL
    let digest: String

    init?(url: URL) {
        let value = url.absoluteString
        guard value.hasPrefix("rc-visual:"), value.utf8.count == 74 else { return nil }
        let digest = String(value.dropFirst(10))
        guard Self.isDigest(digest) else { return nil }
        self.url = url
        self.digest = digest
    }

    func verify(_ data: Data) throws -> String {
        guard data.count <= Self.maximumBytes else { throw HTMLVisualError.tooLarge }
        guard let html = String(data: data, encoding: .utf8) else { throw HTMLVisualError.invalidUTF8 }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == digest else { throw HTMLVisualError.digestMismatch }
        return html
    }

    static let maximumBytes = 2 << 20

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum HTMLVisualPreparationOutcome: Equatable, Sendable {
    case settled(stored: Int, unpreparable: Int)
    case incomplete(missing: Int)
    case interrupted
    case unsupported
}

struct HTMLVisualPreparationContext: Hashable, Sendable {
    let width: Int
    let theme: HTMLVisualTheme
}

enum HTMLVisualError: Error, LocalizedError, Sendable, Equatable {
    case tooLarge
    case invalidUTF8
    case digestMismatch
    case invalidCache

    var errorDescription: String? {
        switch self {
        case .tooLarge: "This visual exceeds the 2 MiB limit."
        case .invalidUTF8: "This visual is not valid UTF-8 HTML."
        case .digestMismatch: "This visual's content does not match its reference."
        case .invalidCache: "The saved visual could not be read."
        }
    }
}

struct VisualManifest: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let sha256: String
        let bytes: Int
        let mime: String

        func verify(_ data: Data) throws {
            guard bytes == data.count, VisualManifest.digest(data) == sha256 else { throw HTMLVisualError.digestMismatch }
        }
    }

    let version: Int
    let entry: String
    let files: [String: Asset]

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ data: Data, for reference: HTMLVisualReference) throws -> Self {
        guard data.count <= 4 << 20 else { throw HTMLVisualError.tooLarge }
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        guard manifest.entry == "index.html", let entry = manifest.files[manifest.entry],
              entry.bytes <= 16 << 20, manifest.files.count <= 2048,
              manifest.version == 1 ? digest(data) == reference.digest :
              (manifest.version == 0 && manifest.files.count == 1 && entry.sha256 == reference.digest)
        else { throw HTMLVisualError.digestMismatch }
        var sizes: [String: Int] = [:]
        var size = manifest.version == 1 ? data.count : 0
        for (path, file) in manifest.files {
            guard path.utf8.count <= 1024, !path.contains("\\"), !path.contains(":"), !path.contains("\0"),
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  HTMLVisualReference.isDigest(file.sha256), file.bytes >= 0
            else { throw HTMLVisualError.invalidCache }
            if let existing = sizes.updateValue(file.bytes, forKey: file.sha256) {
                guard existing == file.bytes else { throw HTMLVisualError.invalidCache }
            } else {
                guard file.bytes <= (256 << 20) - size else { throw HTMLVisualError.tooLarge }
                size += file.bytes
            }
        }
        return manifest
    }
}

struct VisualDocument: Sendable {
    typealias Reader = @Sendable (String, VisualManifest.Asset, Range<Int>?) async throws -> Data
    let html: String
    let files: [String: VisualManifest.Asset]
    private let reader: Reader

    init(html: String) {
        self.html = html
        files = [:]
        reader = { _, _, _ in throw URLError(.fileDoesNotExist) }
    }

    init(manifest: VisualManifest, read: @escaping Reader) async throws {
        guard let entry = manifest.files[manifest.entry] else { throw HTMLVisualError.invalidCache }
        let bytes = try await read(manifest.entry, entry, nil)
        guard let html = String(data: bytes, encoding: .utf8) else { throw HTMLVisualError.invalidUTF8 }
        self.html = html
        files = manifest.files
        reader = read
    }

    func read(_ path: String, _ asset: VisualManifest.Asset, _ range: Range<Int>?) async throws -> Data {
        do {
            return try await reader(path, asset, range)
        } catch where Task.isCancelled {
            throw CancellationError()
        }
    }
}
