import Foundation

struct VisualPin: Sendable, Equatable, Codable {
    let title: String
    let version: String
    let label: String
    let selector: String
}

struct VisualContext: Sendable, Equatable, Codable {
    struct Pin: Sendable, Equatable, Codable {
        let n: Int
        let label: String
        let selector: String
    }

    struct StatePointer: Sendable, Equatable, Codable {
        let revision: Int
        let path: String
    }

    let title: String
    let version: String
    var open: Bool
    var sent: Bool
    var pins: [Pin]
    var errors: [String]
    var state: StatePointer?

    static let maximumPerMessage = 4
    static let maximumPins = 9
    static let maximumErrors = 5
    static let maximumErrorBytes = 500

    var isValid: Bool {
        title.unicodeScalars.contains { !$0.properties.isWhitespace }
            && title.utf8.count <= 200
            && !title.unicodeScalars.contains { $0.properties.generalCategory == .control }
            && version.utf8.count == 64
            && version.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && pins.count <= Self.maximumPins
            && pins.enumerated().allSatisfy { $0.offset + 1 == $0.element.n && $0.element.label.unicodeScalars.count <= 80 }
            && errors.count <= Self.maximumErrors
            && errors.allSatisfy { $0.utf8.count <= Self.maximumErrorBytes }
            && (state.map { $0.revision > 0 && $0.revision <= 9_007_199_254_740_991 && $0.path.hasPrefix("/") } ?? true)
    }
}

extension VisualContext {
    private enum CodingKeys: String, CodingKey {
        case title, version, open, sent, pins, errors, state
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        version = try values.decode(String.self, forKey: .version)
        open = try values.decode(Bool.self, forKey: .open)
        sent = try values.decode(Bool.self, forKey: .sent)
        pins = try values.decode([Pin].self, forKey: .pins)
        errors = try values.decode([String].self, forKey: .errors)
        state = values.contains(.state) ? try values.decode(StatePointer.self, forKey: .state) : nil
    }
}
