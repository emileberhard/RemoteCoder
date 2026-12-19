import SwiftUI

struct UsageComparison: View {
    let accounts: [SubscriptionUsage]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var columns: [Column] {
        [.fiveHour, .weekly] + Set(accounts.flatMap { $0.rows.compactMap(\.model) }).sorted().map(Column.model)
    }

    var body: some View {
        let columns = columns
        if dynamicTypeSize.isAccessibilitySize || accounts.contains(where: { $0.notice != nil }) {
            stacked(columns: columns)
        } else {
            ViewThatFits(in: .horizontal) {
                grid(columns: columns)
                stacked(columns: columns)
            }
        }
    }

    private func grid(columns: [Column]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 4, verticalSpacing: 12) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                ForEach(columns) { column in
                    Text(column.title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                }
            }
            .accessibilityHidden(true)
            ForEach(accounts) { account in
                GridRow(alignment: .firstTextBaseline) {
                    UsageAccountName(title: account.title, verified: account.verified)
                    ForEach(columns) { column in
                        value(account: account, column: column)
                    }
                    status(account: account)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .scaledFont(.caption2)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func stacked(columns: [Column]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(accounts) { account in
                VStack(alignment: .leading, spacing: 6) {
                    UsageAccountName(title: account.title, verified: account.verified).scaledFont(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    status(account: account).scaledFont(.caption)
                    if let notice = account.notice, account.unavailable == nil {
                        Text(notice).scaledFont(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(columns) { column in
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Text(column.title).foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                value(account: account, column: column)
                            }
                            VStack(alignment: .leading) {
                                Text(column.title).foregroundStyle(.secondary)
                                value(account: account, column: column)
                            }
                        }
                        .scaledFont(.subheadline)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func value(account: SubscriptionUsage, column: Column) -> some View {
        let row = account.rows.filter(column.includes).min { $0.remainingPercent < $1.remainingPercent }
        return Text(row.map { "\($0.remainingPercent)%" } ?? "—")
            .fontWeight(.semibold)
            .monospacedDigit()
            .foregroundStyle(row?.remainingColor ?? .secondary)
            .accessibilityLabel("\(column.title) allowance")
            .accessibilityValue(row.map { "\($0.remainingPercent) percent left\($0.isStale ? ", last known" : "")" } ?? "Not reported")
    }

    @ViewBuilder
    private func status(account: SubscriptionUsage) -> some View {
        if let unavailable = account.unavailable {
            if let availableAt = account.availableAt {
                Text(usageReturnTime(availableAt))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(unavailable)
            } else {
                Text(unavailable).foregroundStyle(.secondary)
            }
        } else if !account.marks.isEmpty {
            let marks = account.marks
            Text(marks.joined(separator: " · "))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.quaternary, in: .capsule)
                .accessibilityLabel("Automatic: \(marks.joined(separator: ", "))")
        }
    }

    private enum Column: Hashable, Identifiable {
        case fiveHour, weekly, model(String)
        var id: Self { self }
        var title: String {
            switch self {
            case .fiveHour: "5h"
            case .weekly: "Week"
            case .model(let name): ClaudeModelCatalog.familyDisplayName(for: name)
            }
        }
        func includes(_ window: CodexUsageLimitRow) -> Bool {
            switch self {
            case .fiveHour: window.kind == .fiveHour
            case .weekly: window.kind == .weekly
            case .model(let name): window.model == name
            }
        }
    }
}

func usageReturnTime(_ timestamp: Double) -> String {
    let date = Date(timeIntervalSince1970: timestamp)
    return date.formatted(Calendar.autoupdatingCurrent.isDateInToday(date)
        ? .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        : .dateTime.month(.abbreviated).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
}

struct UsageAccountName: View {
    let title: String
    let verified: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
            if verified {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Cyber Verification Program")
                    .tooltip("Cyber Verification Program")
            }
        }
    }
}
