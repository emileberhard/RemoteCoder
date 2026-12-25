import Foundation
import Network

@MainActor
final class HTMLTestServer {
    let listener: NWListener
    private(set) var port: UInt16 = 0
    private(set) var requests: Set<String> = []
    var frameScript = ""
    private var started = false
    private var held: [String: [() -> Void]] = [:]

    private init() throws { listener = try NWListener(using: .tcp) }

    static func start() async throws -> HTMLTestServer {
        let server = try HTMLTestServer()
        server.listener.newConnectionHandler = { [weak server] connection in
            Task { @MainActor in server?.receive(connection) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            server.listener.stateUpdateHandler = { [weak server] state in
                Task { @MainActor in
                    guard let server, !server.started else { return }
                    switch state {
                    case .ready:
                        server.started = true
                        guard let port = server.listener.port?.rawValue else {
                            continuation.resume(throwing: URLError(.cannotConnectToHost))
                            return
                        }
                        server.port = port
                        continuation.resume()
                    case .failed(let error):
                        server.started = true
                        continuation.resume(throwing: error)
                    default: break
                    }
                }
            }
            server.listener.start(queue: .main)
        }
        return server
    }

    func hold(_ path: String) { held[path] = [] }

    func release(_ path: String) {
        for send in held.removeValue(forKey: path) ?? [] { send() }
    }

    private func receive(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            Task { @MainActor in
                guard let self, let data,
                      let firstLine = String(data: data, encoding: .utf8)?.components(separatedBy: "\r\n").first else {
                    connection.cancel()
                    return
                }
                let parts = firstLine.split(separator: " ")
                guard parts.count >= 2 else { connection.cancel(); return }
                let path = String(parts[1])
                self.requests.insert(path)
                let mime: String
                let body: Data
                switch path {
                case "/commands/live":
                    mime = "application/octet-stream"
                    body = Data([1, 0, 0, 0, 5]) + Data("clean".utf8) + Data([3, 0, 0, 0, 4, 0, 0, 0, 0])
                case "/style.css":
                    mime = "text/css"; body = Data("h1{color:rgb(12,34,56)}".utf8)
                case "/script.js":
                    mime = "text/javascript"; body = Data("document.body.dataset.external='loaded';".utf8)
                case "/data.json":
                    mime = "application/json"; body = Data("{\"value\":\"Network fetched\"}".utf8)
                case "/image.gif":
                    mime = "image/gif"
                    guard let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7") else { connection.cancel(); return }
                    body = image
                case "/submit":
                    mime = "text/html"; body = Data("<!doctype html><title>Form submitted</title>Submitted".utf8)
                default:
                    mime = "text/html"; body = Data("<!doctype html><title>Frame</title>Embedded frame<script>\(self.frameScript)</script>".utf8)
                }
                var response = Data("HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n".utf8)
                response.append(body)
                let send = { connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() }) }
                if self.held[path] == nil { send() } else { self.held[path]?.append(send) }
            }
        }
    }
}
