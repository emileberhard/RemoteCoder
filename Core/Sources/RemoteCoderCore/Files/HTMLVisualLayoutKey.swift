import Foundation

struct HTMLVisualTheme: Codable, Hashable, Sendable {
    let fontSize: Double
    let text: String
    let secondaryText: String
    let background: String
    let surface: String
    let accent: String
    let isDark: Bool
}

struct HTMLVisualLayoutKey: Codable, Hashable, Sendable {
    let rendererVersion: Int
    let digest: String
    let width: Int
    let theme: HTMLVisualTheme

    init(digest: String, width: Int, theme: HTMLVisualTheme) {
        rendererVersion = 1
        self.digest = digest
        self.width = width
        self.theme = theme
    }
}

enum HTMLVisualInlineHeight {
    static let maximumPoints = 6_000.0
    static let comfortableShare = 0.85

    static func limit(interfaceScale: Double) -> Double {
        maximumPoints * interfaceScale
    }

    static func fits(_ height: Double, transcriptHeight: Double) -> Bool {
        height <= transcriptHeight * comfortableShare
    }
}

struct HTMLVisualTranscriptHeight: Equatable {
    private var width: Int?
    private var latest: Double?
    private(set) var available: Double?

    mutating func observe(height: Double) {
        guard height > 0 else { return }
        latest = height
        if height > available ?? 0 { available = height }
    }

    mutating func observe(width: Int) {
        guard width != self.width else { return }
        self.width = width
        available = latest
    }
}
