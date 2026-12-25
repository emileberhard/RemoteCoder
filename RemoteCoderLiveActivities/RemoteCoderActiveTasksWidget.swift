import ActivityKit
import SwiftUI
import WidgetKit

private typealias ContentState = RemoteCoderActiveTasksAttributes.ContentState

struct LiveActivityGlyph: View {
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        Image("LiveActivityAppGlyph")
            .resizable()
            .renderingMode(.original)
            .widgetAccentedRenderingMode(.fullColor)
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

private struct ChatRow: Identifiable {
    enum Status {
        case question
        case finished
        case running(isCurrent: Bool)
    }

    let id: String
    let title: String
    let status: Status
    let date: Date?
    let url: URL?

    var isRunning: Bool {
        if case .running = status { true } else { false }
    }
}

private extension RemoteCoderActiveTasksAttributes {
    func rows(for state: ContentState, isStale: Bool) -> [ChatRow] {
        let unavailable = state.unavailableHostIDs ?? []
        let attention = (state.attention ?? []).map {
            ChatRow(
                id: $0.id,
                title: $0.title ?? "Untitled chat",
                status: $0.reason == .question ? .question : .finished,
                date: $0.completedAtUnixSeconds.map(Date.init(timeIntervalSince1970:)),
                url: url(for: $0))
        }
        let running = (state.running ?? []).map { row in
            ChatRow(
                id: row.id,
                title: row.title ?? "Untitled chat",
                status: .running(isCurrent: !isStale && !unavailable.contains(where: { $0 == row.hostID })),
                date: Date(timeIntervalSince1970: row.startedAtUnixSeconds),
                url: url(for: row))
        }
        return attention + running
    }
}

private extension ContentState {
    var hasUnlistedWork: Bool { activeTaskCount > (running?.count ?? 0) }

    var remainder: String? {
        let listed = attention?.count ?? 0
        let waiting = attentionCount ?? listed
        let more = waiting <= listed ? nil : listed == 0 ? "\(waiting) waiting" : "+\(waiting - listed) more"
        let parts = [more, unavailableSummary].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct RunningIndicator: View {
    let count: Int
    let size: CGFloat

    var body: some View {
        let lineWidth = size / 11

        ZStack {
            Circle()
                .strokeBorder(.tint.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .inset(by: lineWidth / 2)
                .trim(from: 0, to: 0.7)
                .stroke(.tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(Double(count) * 120 - 90))
            Text("\(count)")
                .font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))
        }
        .frame(width: size, height: size)
        .animation(.easeInOut(duration: 0.8), value: count)
        .accessibilityElement()
        .accessibilityLabel("\(count) running")
    }
}

private struct StatusMark: View {
    let status: ChatRow.Status

    var body: some View {
        switch status {
        case .question:
            Image(systemName: "questionmark.bubble.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Has a question")
        case .finished:
            Circle()
                .fill(.tint)
                .frame(width: 9, height: 9)
                .accessibilityLabel("Finished")
        case .running(let isCurrent):
            Circle()
                .trim(from: 0, to: 0.7)
                .stroke(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 11, height: 11)
                .accessibilityLabel("Running")
                .accessibilityHidden(!isCurrent)
        }
    }
}

private struct RowTime: View {
    let row: ChatRow

    var body: some View {
        if let date = row.date {
            Group {
                switch row.status {
                case .running(isCurrent: true):
                    Text(.durationOffset(to: date), format: .units(allowed: [.hours, .minutes], width: .narrow))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 56, alignment: .trailing)
                case .running(isCurrent: false):
                    Text("Started \(date, style: .time)")
                case .question, .finished:
                    Text(date, style: .time)
                }
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }
}

private struct ChatRows: View {
    static let markWidth: CGFloat = 16
    static let spacing: CGFloat = 6

    let rows: [ChatRow]
    let remainder: String?
    let rowHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                if let url = row.url {
                    Link(destination: url) { content(row) }
                } else {
                    content(row)
                }
            }
            if let remainder {
                Text(remainder)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, rows.isEmpty ? 0 : Self.markWidth + Self.spacing)
                    .frame(minHeight: rows.isEmpty ? rowHeight : nil)
            }
        }
        .lineLimit(1)
    }

    private func content(_ row: ChatRow) -> some View {
        HStack(spacing: Self.spacing) {
            StatusMark(status: row.status)
                .font(.footnote)
                .frame(width: Self.markWidth)
            Text(row.title)
                .font(.subheadline)
                .fontWeight(row.isRunning ? .medium : .semibold)
                .foregroundStyle(row.isRunning ? .secondary : .primary)
                .allowsTightening(true)
            Spacer(minLength: 0)
            RowTime(row: row)
        }
        .frame(minHeight: rowHeight)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private struct CompactStatus: View {
    let state: ContentState
    let size: CGFloat

    var body: some View {
        let waiting = state.attentionCount ?? state.attention?.count ?? 0
        if state.attention?.first?.reason == .question {
            Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: size * 0.7, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityLabel("Has a question")
        } else if waiting > 0 {
            Text("\(waiting)")
                .font(.system(size: size * 0.55, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(.tint, in: Circle())
                .accessibilityLabel("\(waiting) waiting")
        } else if state.activeTaskCount > 0 {
            RunningIndicator(count: state.activeTaskCount, size: size)
        } else if let unavailable = state.unavailableSummary {
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: size * 0.7, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(unavailable)
        }
    }
}

private struct CompactLeading: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var isLimitedInWidth
    let state: ContentState

    var body: some View {
        if isLimitedInWidth {
            CompactStatus(state: state, size: 18)
        } else {
            LiveActivityGlyph(size: 18, cornerRadius: 4)
        }
    }
}

private struct CompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var isLimitedInWidth
    let state: ContentState

    var body: some View {
        if !isLimitedInWidth {
            CompactStatus(state: state, size: 18)
        }
    }
}

private struct ActiveTasksLockScreen: View {
    private static let rowHeight: CGFloat = 30

    let rows: [ChatRow]
    let state: ContentState

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(spacing: 4) {
                LiveActivityGlyph(size: 24, cornerRadius: 0)
                    .frame(height: Self.rowHeight)
                if state.hasUnlistedWork {
                    Spacer(minLength: 0)
                    RunningIndicator(count: state.activeTaskCount, size: 24)
                }
            }
            ChatRows(rows: rows, remainder: state.remainder, rowHeight: Self.rowHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

struct RemoteCoderActiveTasksWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RemoteCoderActiveTasksAttributes.self) { context in
            ActiveTasksLockScreen(
                rows: context.attributes.rows(for: context.state, isStale: context.isStale),
                state: context.state)
                .widgetURL(context.attributes.tapURL(for: context.state))
        } dynamicIsland: { context in
            let state = context.state

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LiveActivityGlyph(size: 24, cornerRadius: 0)
                        .padding(.leading, 6)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    if state.hasUnlistedWork {
                        RunningIndicator(count: state.activeTaskCount, size: 24)
                            .padding(.trailing, 6)
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    ChatRows(
                        rows: context.attributes.rows(for: state, isStale: context.isStale),
                        remainder: state.remainder,
                        rowHeight: 25)
                }
            } compactLeading: {
                CompactLeading(state: state)
            } compactTrailing: {
                CompactTrailing(state: state)
            } minimal: {
                CompactStatus(state: state, size: 16)
            }
            .keylineTint(state.attention?.first.map { $0.reason == .question ? .orange : .accentColor })
            .widgetURL(context.attributes.tapURL(for: state))
        }
    }
}
