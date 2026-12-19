import Foundation

func usageFailure(_ reason: String, observedAt: Double?) -> String {
    guard let observedAt else { return reason }
    let time = Date(timeIntervalSince1970: observedAt).formatted(date: .abbreviated, time: .standard)
    return "\(reason) · Last checked \(time)"
}

extension ProviderAccountSnapshot {
    var usageNotice: String? {
        if stale || state != .ready {
            return usageFailure(error ?? (state == .ready ? "Last known usage" : state.title), observedAt: observedAt)
        }
        return nil
    }

    var notReadyReason: String? {
        guard state != .ready else { return nil }
        return error ?? (stale ? nil : state.title)
    }

    var usageStatus: String {
        usageNotice ?? [provider.displayName, plan?.capitalized].compactMap { $0 }.joined(separator: " · ")
    }

    var usageRows: [CodexUsageLimitRow] {
        let now = Date.now
        return windows.map { $0.usageRow(id: $0.id, isStale: stale || state != .ready, warningObservedAt: observedDate, now: now) }
    }
}

extension AccountUsageWindow {
    var kind: UsageWindowKind {
        guard model == nil else { return .other }
        return switch durationMinutes {
        case 300: .fiveHour
        case 10080: .weekly
        default: .other
        }
    }

    var title: String { kind == .other ? label : kind.label }

    func settled(at now: Date) -> AccountUsageWindow {
        guard let resetsAt, resetsAt <= now.timeIntervalSince1970 else { return self }
        return AccountUsageWindow(id: id, label: label, durationMinutes: durationMinutes, usedPercent: 0,
                                  resetsAt: nil, model: model, observedAt: observedAt)
    }

    func usageRow(id: String, isStale: Bool, warningObservedAt: Date?, now: Date) -> CodexUsageLimitRow {
        CodexUsageLimitRow(id: id, title: title, usedPercent: 100 - remainingPercent, kind: kind, model: model, isStale: isStale,
            resetText: resetText(now: now, calendar: .autoupdatingCurrent),
            runOutWarning: kind == .fiveHour ? warningObservedAt.flatMap { UsageRunOutWarning(window: self, observedAt: $0, now: now) } : nil)
    }

    func resetText(now: Date, calendar: Calendar) -> String? {
        guard let resetDate else { return nil }
        let style = Date.FormatStyle(locale: calendar.locale ?? .autoupdatingCurrent, calendar: calendar, timeZone: calendar.timeZone)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: resetDate)).day
        let moment = switch days {
        case 0?: resetDate.formatted(style.hour().minute())
        case .some(1...6): resetDate.formatted(style.weekday(.abbreviated).hour().minute())
        default: resetDate.formatted(style.day().month(.abbreviated))
        }
        return "Resets \(moment)"
    }
}
