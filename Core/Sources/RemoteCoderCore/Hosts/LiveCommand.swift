import Foundation

struct LiveCommandRequest: Encodable, Sendable {
    struct Visual: Encodable, Sendable {
        let threadId: String
        let title: String
        let digest: String
    }

    let visual: Visual?
    let command: [String]
    let cwd: String
    let timeoutMs: Int?
    let finishOnDisconnect: Bool
}

enum LiveCommandEvent: Equatable, Sendable {
    enum Stream: String, Sendable { case stdout, stderr }

    case output(Stream, Data)
    case exit(Int)
}

struct LiveCommandFailure: LocalizedError {
    let errorDescription: String?
}

actor LiveCommand {
    struct End: Sendable {
        let exitCode: Int?
        let errorTail: String
        let duration: Duration
    }

    typealias Connection = @Sendable () async throws -> (URLSession.AsyncBytes, URLResponse)

    static let silenceLimit = Duration.seconds(30)
    private static let unreadable = LiveCommandFailure(errorDescription: "The host sent an unreadable command stream.")

    private let connect: Connection
    private let silenceLimit: Duration
    private let ended: @Sendable (End) -> Void
    private let started = ContinuousClock.now
    private var connection: URLSession.AsyncBytes?
    private var iterator: URLSession.AsyncBytes.Iterator?
    private var reading: Task<LiveCommandEvent, any Error>?
    private var errorTail = Data()
    private var isOver = false
    private var isSilent = false

    init(silenceLimit: Duration = silenceLimit, connect: @escaping Connection, ended: @escaping @Sendable (End) -> Void) {
        self.silenceLimit = silenceLimit
        self.connect = connect
        self.ended = ended
    }

    static func request(_ command: LiveCommandRequest, url: URL, token: String) throws -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(command)
        return request
    }

    func next() async throws -> LiveCommandEvent {
        guard !isOver else { throw CancellationError() }
        let reading = Task { try await read() }
        self.reading = reading
        defer { self.reading = nil }
        do {
            let event = try await reading.value
            guard !isOver else { throw CancellationError() }
            switch event {
            case .output(.stderr, let data): errorTail = Data((errorTail + data).suffix(300))
            case .output: break
            case .exit(let code): finish(exitCode: code)
            }
            return event
        } catch {
            guard !isOver else { throw CancellationError() }
            finish(exitCode: nil)
            throw isSilent ? LiveCommandFailure(errorDescription: "The connection to the host was lost.") : error
        }
    }

    func stop() {
        guard !isOver else { return }
        finish(exitCode: nil)
        reading?.cancel()
    }

    private func finish(exitCode: Int?) {
        isOver = true
        connection?.task.cancel()
        ended(End(exitCode: exitCode, errorTail: String(decoding: errorTail, as: UTF8.self),
                  duration: started.duration(to: .now)))
    }

    private func read() async throws -> LiveCommandEvent {
        if connection == nil {
            let (bytes, response) = try await heard { try await connect() }
            guard !isOver else {
                bytes.task.cancel()
                throw CancellationError()
            }
            connection = bytes
            iterator = bytes.makeAsyncIterator()
            let status = (response as? HTTPURLResponse)?.statusCode
            guard status == 200 else { throw try await Self.refusal(status: status, body: bytes) }
        }
        while true {
            let (kind, payload) = try await heard {
                let header = try await take(5)
                guard header[0] <= 4 else { throw Self.unreadable }
                return (header[0], try await take(header[1...].reduce(0) { $0 << 8 | Int($1) }))
            }
            switch kind {
            case 0: continue
            case 1: return .output(.stdout, payload)
            case 2: return .output(.stderr, payload)
            case 3 where payload.count == 4:
                return .exit(Int(Int32(bitPattern: payload.reduce(0) { $0 << 8 | UInt32($1) })))
            case 4: throw LiveCommandFailure(errorDescription: String(decoding: payload, as: UTF8.self))
            default: throw Self.unreadable
            }
        }
    }

    private func heard<Answer>(_ answer: () async throws -> Answer) async throws -> Answer {
        let silence = Task {
            try await Task.sleep(for: silenceLimit)
            isSilent = true
            connection?.task.cancel()
            reading?.cancel()
        }
        defer { silence.cancel() }
        return try await answer()
    }

    private func take(_ count: Int) async throws -> Data {
        guard var iterator else { throw CancellationError() }
        var data = Data(capacity: count)
        while data.count < count {
            guard let byte = try await iterator.next() else {
                throw LiveCommandFailure(errorDescription: "The connection to the command ended.")
            }
            data.append(byte)
        }
        self.iterator = iterator
        return data
    }

    private static func refusal(status: Int?, body: URLSession.AsyncBytes) async throws -> LiveCommandFailure {
        struct Refusal: Decodable { let error: String }
        guard status != 404 else {
            return LiveCommandFailure(errorDescription: "Live commands need a newer RemoteCoder on this host.")
        }
        var data = Data()
        for try await byte in body.prefix(4096) { data.append(byte) }
        let reason = try? JSONDecoder().decode(Refusal.self, from: data).error
        return LiveCommandFailure(errorDescription: reason ?? "The host refused the command.")
    }
}
