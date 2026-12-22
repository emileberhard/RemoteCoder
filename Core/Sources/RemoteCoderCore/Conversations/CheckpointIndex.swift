import Foundation

struct CheckpointIndex: Codable, Sendable {
    struct Files: Codable, Equatable, Sendable {
        let inode: UInt64
        let mainBytes: Int
        let mainModified: Int64
        let walBytes: Int
        let walModified: Int64

        init?(database: URL) {
            guard let main = Self.status(database.path) else { return nil }
            let wal = Self.status(database.path + "-wal").flatMap { $0.st_size > 0 ? $0 : nil }
            inode = main.st_ino
            mainBytes = Int(main.st_size)
            mainModified = Self.nanoseconds(main)
            walBytes = wal.map { Int($0.st_size) } ?? 0
            walModified = wal.map(Self.nanoseconds) ?? 0
        }

        var bytes: Int { mainBytes + walBytes }
        var modified: Date { Date(timeIntervalSince1970: Double(mainModified) / 1_000_000_000) }

        private static func status(_ path: String) -> stat? {
            var status = stat()
            return lstat(path, &status) == 0 ? status : nil
        }

        private static func nanoseconds(_ status: stat) -> Int64 {
            Int64(status.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(status.st_mtimespec.tv_nsec)
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        let files: Files
        let threadID: String?
        let localBytes: Int
        let historyExhausted: Bool
        let contents: CheckpointInventory.Contents
    }

    private struct Conversation: Codable {
        let id: UUID
        let entry: Entry
    }

    private(set) var entries: [UUID: Entry]

    init(entries: [UUID: Entry] = [:]) { self.entries = entries }

    init(from decoder: any Decoder) throws {
        let conversations = try decoder.singleValueContainer().decode([Conversation].self)
        entries = Dictionary(conversations.map { ($0.id, $0.entry) }) { _, last in last }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries.map { Conversation(id: $0.key, entry: $0.value) })
    }

    private static func file(in directory: URL) -> URL { directory.appending(path: "index.json") }

    static func read(from directory: URL) throws -> CheckpointIndex {
        let file = file(in: directory)
        guard FileManager.default.fileExists(atPath: file.path) else { return CheckpointIndex() }
        return try JSONDecoder().decode(CheckpointIndex.self, from: Data(contentsOf: file))
    }

    @concurrent func write(to directory: URL) async throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: directory),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
