import Foundation

struct AntigravityStatus: Decodable, Equatable, Sendable {
    enum Health: Equatable, Sendable {
        case ready
        case unavailable
        case unknown
    }

    let enabled: Bool
    let plan: String?
    let modelAvailable: Bool?
    let error: String?
    private let status: String?

    var health: Health {
        switch status {
        case "ok": .ready
        case "unavailable": .unavailable
        default: .unknown
        }
    }
}
