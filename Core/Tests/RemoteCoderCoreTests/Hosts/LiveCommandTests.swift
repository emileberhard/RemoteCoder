import Foundation
import Synchronization
import Testing
@testable import RemoteCoderCore

@Suite struct LiveCommandTests {
    private static func frame(_ kind: UInt8, _ payload: Data) -> Data {
        Data([kind]) + withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) } + payload
    }

    private static func command(_ host: String, status: Int = 200, chunks: [Data], ends: Bool = true,
                                silenceLimit: Duration = LiveCommand.silenceLimit,
                                ended: @escaping @Sendable (LiveCommand.End) -> Void = { _ in }) throws -> LiveCommand {
        StreamProtocol.responses.withLock { $0[host] = StreamProtocol.Response(status: status, chunks: chunks, ends: ends) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamProtocol.self]
        let session = URLSession(configuration: configuration)
        let url = try #require(URL(string: "http://\(host)/commands/live"))
        let command = LiveCommandRequest(visual: .init(threadId: "t", title: "Test", digest: "a"),
            command: ["true"], cwd: "/", timeoutMs: nil, finishOnDisconnect: false)
        let request = try LiveCommand.request(command, url: url, token: "t")
        return LiveCommand(silenceLimit: silenceLimit, connect: { try await session.bytes(for: request) }, ended: ended)
    }

    @Test(.timeLimit(.minutes(1))) func readsFramesSplitAcrossChunksUntilTheExitCode() async throws {
        let stream = Self.frame(0, Data()) + Self.frame(1, Data("héllo".utf8)) + Self.frame(2, Data("bad".utf8))
            + Self.frame(3, Data([0xFF, 0xFF, 0xFF, 0xFE]))
        let end = Mutex<LiveCommand.End?>(nil)
        let command = try Self.command("frames.test", chunks: [stream.prefix(8), stream.dropFirst(8).prefix(9), stream.dropFirst(17)]) { value in
            end.withLock { $0 = value }
        }
        #expect(try await command.next() == .output(.stdout, Data("héllo".utf8)))
        #expect(try await command.next() == .output(.stderr, Data("bad".utf8)))
        #expect(try await command.next() == .exit(-2))
        #expect(end.withLock { $0?.exitCode } == -2)
        #expect(end.withLock { $0?.errorTail } == "bad")
        await #expect(throws: CancellationError.self) { try await command.next() }
    }

    @Test(.timeLimit(.minutes(1))) func stoppingClosesTheConnectionAndEndsAPendingRead() async throws {
        let command = try Self.command("stop.test", chunks: [Self.frame(1, Data("x".utf8))], ends: false)
        #expect(try await command.next() == .output(.stdout, Data("x".utf8)))
        let pending = Task { try await command.next() }
        await Task.yield()
        await command.stop()
        await #expect(throws: CancellationError.self) { try await pending.value }
        while !StreamProtocol.stopped.withLock({ $0.contains("stop.test") }) { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test(.timeLimit(.minutes(1))) func aSilentHostEndsTheCommandButAPausedReaderDoesNot() async throws {
        let frame = Self.frame(1, Data("x".utf8))
        let command = try Self.command("silent.test", chunks: [frame + frame], ends: false, silenceLimit: .milliseconds(50))
        _ = try await command.next()
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await command.next() == .output(.stdout, Data("x".utf8)))
        let unanswered = LiveCommand(silenceLimit: .milliseconds(50), connect: {
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        }) { _ in }
        for silent in [command, unanswered] {
            let failure = await #expect(throws: LiveCommandFailure.self) { try await silent.next() }
            #expect(failure?.errorDescription == "The connection to the host was lost.")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("old.test", 404, "", "Live commands need a newer RemoteCoder on this host."),
        ("busy.test", 503, #"{"error":"Busy."}"#, "Busy."),
        ("cut.test", 200, "", "The connection to the command ended."),
    ])
    func explainsWhyACommandCannotRun(host: String, status: Int, body: String, message: String) async throws {
        let command = try Self.command(host, status: status, chunks: [Data(body.utf8)])
        let failure = await #expect(throws: LiveCommandFailure.self) { try await command.next() }
        #expect(failure?.errorDescription == message)
    }
}

private final class StreamProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let chunks: [Data]
        let ends: Bool
    }

    static let responses = Mutex<[String: Response]>([:])
    static let stopped = Mutex<Set<String>>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host(), let stub = Self.responses.withLock({ $0[host] }),
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/octet-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks where !chunk.isEmpty { client?.urlProtocol(self, didLoad: chunk) }
        if stub.ends { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {
        guard let host = request.url?.host() else { return }
        _ = Self.stopped.withLock { $0.insert(host) }
    }
}
