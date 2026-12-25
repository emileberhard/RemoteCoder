import SwiftUI

enum AppThemeID: String, CaseIterable, Identifiable {
    case caribbeanSunset
    case midnightOcean
    case forestDusk
    case orchidNight
    case paperLight
    case night

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .caribbeanSunset:
            return "Caribbean Sunset"
        case .midnightOcean:
            return "Midnight Ocean"
        case .forestDusk:
            return "Forest Dusk"
        case .orchidNight:
            return "Orchid Night"
        case .paperLight:
            return "Paper"
        case .night:
            return "Neutral"
        }
    }
}

struct AppTheme: Identifiable {
    struct Colors {
        let accentTint: Color
    }

    let id: AppThemeID
    let colors: Colors
}

extension AppTheme {
    func surfaceTint(for colorScheme: ColorScheme) -> Color {
        let isLight = colorScheme == .light
        let accent: Color = switch (id, colorScheme) {
        case (.night, .light): .black
        case (.paperLight, .dark): .white
        default: colors.accentTint
        }
        return accent.mix(with: isLight ? .white : .black, by: isLight ? 0.60 : 0.70)
            .opacity(isLight ? 0.66 : 0.70)
    }

    var drawerHostForeground: Color {
        Color.secondary.mix(with: colors.accentTint, by: 0.50)
    }

    func filledAccentForeground(for colorScheme: ColorScheme) -> Color {
        switch id {
        case .paperLight:
            return .white
        case .night:
            return .black.opacity(colorScheme == .light ? 0.84 : 0.90)
        case .caribbeanSunset, .midnightOcean, .forestDusk, .orchidNight:
            return colorScheme == .light ? .black.opacity(0.84) : .white
        }
    }
}

extension AppTheme {
    static func theme(for id: AppThemeID) -> AppTheme {
        let accentTint = switch id {
        case .caribbeanSunset: Color(red: 0.86, green: 0.35, blue: 0.18) // bright blood orange
        case .midnightOcean: Color(red: 0.20, green: 0.80, blue: 0.90) // aqua
        case .forestDusk: Color(red: 0.30, green: 0.90, blue: 0.55) // bright mint
        case .orchidNight: Color(red: 0.95, green: 0.35, blue: 0.78) // bright pink
        case .paperLight: Color(red: 0.18, green: 0.20, blue: 0.24) // graphite
        case .night: Color(red: 0.92, green: 0.93, blue: 0.95) // almost-white
        }
        return AppTheme(id: id, colors: Colors(accentTint: accentTint))
    }
}

extension Color {
    static var appSubtleFill: Color { .primary.opacity(0.065) }
    static var appSelectedFill: Color { .primary.opacity(0.13) }
    static var appHairline: Color { .primary.opacity(0.12) }
}
