import Foundation

struct ReplyBase: Sendable {
    let result: Data
    let chunks: String

    static let none = ReplyBase(result: Data(), chunks: "")
}

struct ReplyKey: Hashable, Sendable {
    private static let repeatedReads: Set<String> = [
        "antigravity/thread/list", "changes/summary", "changes/turn", "claude/thread/list", "conversation/agents/list",
        "conversation/marks/read", "conversation/metadata/read", "daemon/activeTurns", "fs/readDirectory", "model/list",
        "preferences/read", "thread/items/list", "thread/list", "thread/turns/list",
    ]

    let method: String
    let params: Data

    init?(method: String, params: JSONValue?) {
        guard Self.repeatedReads.contains(method) else { return nil }
        var fields = params?.objectValue ?? [:]
        fields["knownRevision"] = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let params = try? encoder.encode(fields) else { return nil }
        self.method = method
        self.params = params
    }
}

struct ReplyBases {
    private static let byteLimit = 8 << 20
    private var bases: [ReplyKey: ReplyBase] = [:]
    private var recency: [ReplyKey] = []
    private var bytes = 0

    subscript(key: ReplyKey) -> ReplyBase { bases[key] ?? .none }

    mutating func store(_ base: ReplyBase, for key: ReplyKey) {
        remove(key)
        guard base.result.count <= Self.byteLimit else { return }
        bases[key] = base
        recency.append(key)
        bytes += base.result.count
        while bytes > Self.byteLimit { remove(recency[0]) }
    }

    mutating func remove(_ key: ReplyKey) {
        guard let removed = bases.removeValue(forKey: key) else { return }
        bytes -= removed.result.count
        recency.removeAll { $0 == key }
    }
}

nonisolated enum ReplyDelta {
    struct Resolved: Sendable {
        let frame: Data
        let base: ReplyBase
    }

    private struct Changes: Decodable {
        enum Part: Decodable {
            case copy(offset: Int, length: Int)
            case literal(String)

            init(from decoder: any Decoder) throws {
                if let text = try? decoder.singleValueContainer().decode(String.self) {
                    self = .literal(text)
                    return
                }
                var range = try decoder.unkeyedContainer()
                self = .copy(offset: try range.decode(Int.self), length: try range.decode(Int.self))
            }
        }

        let rcDelta: [Part]
    }

    static let opening = Data(#"{"rcChunks":""#.utf8)

    @concurrent
    static func resolve(_ frame: Data, id: Int64, from base: ReplyBase) async throws -> Resolved? {
        guard frame.starts(with: opening) else { return nil }
        let table = frame[(frame.startIndex + opening.count)...].prefix { $0 != UInt8(ascii: "\"") }
        let chunks = String(decoding: table, as: UTF8.self)
        let body = frame[(table.endIndex + 1)...]
        let whole = Data(#","id":\#(id),"result":"#.utf8)
        if body.starts(with: whole) {
            return Resolved(frame: frame, base: ReplyBase(result: body.dropFirst(whole.count).dropLast(), chunks: chunks))
        }
        var result = Data(capacity: base.result.count + frame.count)
        for part in try JSONDecoder().decode(Changes.self, from: frame).rcDelta {
            switch part {
            case .literal(let text):
                result.append(contentsOf: text.utf8)
            case .copy(let offset, let length):
                guard offset >= 0, length >= 0, offset + length <= base.result.count else {
                    throw GatewayClient.ClientError.invalidResponse
                }
                result.append(base.result.dropFirst(offset).prefix(length))
            }
        }
        var rebuilt = Data(#"{"id":\#(id),"result":"#.utf8)
        rebuilt.reserveCapacity(rebuilt.count + result.count + 1)
        rebuilt.append(result)
        rebuilt.append(UInt8(ascii: "}"))
        return Resolved(frame: rebuilt, base: ReplyBase(result: result, chunks: chunks))
    }
}
