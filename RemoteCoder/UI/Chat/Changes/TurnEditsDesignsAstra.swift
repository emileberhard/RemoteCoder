#if DEBUG
import SwiftUI

private struct AstraFile: Identifiable {
    let path: String
    let preview: EditPreview
    let added: Int
    let removed: Int

    init(_ change: CodexAppServerV2.FileUpdateChange) {
        path = String(change.path.dropFirst(PreviewFixtures.workingDirectory.count + 1))
        preview = EditPreview(change)
        guard let counts = preview.counts else { preconditionFailure() }
        added = counts.additions
        removed = counts.deletions
    }

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var counts: some View { DiffCounts(additions: added, deletions: removed) }
}

private struct AstraTurn {
    let scenario: TurnEditsScenarioTurn
    let files: [AstraFile]
    let totals: ChangeTotals.Lines
    let focus: Int

    init(_ scenario: TurnEditsScenarioTurn, focus: Int) {
        self.scenario = scenario
        files = scenario.changes.map(AstraFile.init)
        guard let lines = scenario.edits.totals.lines else { preconditionFailure() }
        totals = lines
        self.focus = focus
    }

    var file: AstraFile { files[focus] }
    var counts: some View { DiffCounts(additions: totals.additions, deletions: totals.deletions) }

    static let large = AstraTurn(TurnEditsScenario.large, focus: 4)
    static let small = AstraTurn(TurnEditsScenario.small, focus: 0)
}

private struct AstraPatch: View {
    private let rows: [DiffRow]

    init(_ file: AstraFile) {
        let lines = file.preview.lines
        let indent = lines.map { $0.text.prefix(while: { $0 == " " }).count }.min() ?? 0
        rows = ChangeReviewPreparation.plainPreview(lines.map {
            DiffLine(kind: $0.kind, text: String($0.text.dropFirst(indent)),
                     oldNumber: $0.oldNumber, newNumber: $0.newNumber)
        })
    }

    var body: some View {
        let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
        VStack(spacing: 0) {
            ForEach(rows) { row in
                if case .line(let kind) = row.kind {
                    DiffLineView(row: row, kind: kind, gutterDigits: digits)
                }
            }
        }
        .padding(.vertical, 6)
        .background(.background.opacity(0.7))
        .clipShape(.rect(cornerRadius: 10))
    }
}

private struct AstraMap: View {
    struct Area: Identifiable {
        let label: String
        let icon: String
        let files: [AstraFile]
        var id: String { label }
    }

    let turn: AstraTurn
    let areas: [Area]
    let selected: Int?

    init(turn: AstraTurn, selected: Int?) {
        self.turn = turn
        self.selected = selected
        if turn.files.count == 2 {
            areas = [Area(label: "Padding", icon: "arrow.left.and.right", files: [turn.files[0]]),
                     Area(label: "Height", icon: "arrow.up.and.down", files: [turn.files[1]])]
        } else {
            areas = [("Core", "Core", "shippingbox"), ("RemoteCoder", "App", "iphone"),
                     ("host-daemon-rs", "Gateway", "server.rack"), ("web-client", "Web", "globe"),
                     ("docs", "Docs", "book")].map { root, title, symbol in
                Area(label: title, icon: symbol, files: turn.files.filter { $0.path.hasPrefix(root + "/") })
            }
        }
    }

    var body: some View {
        ChatScreenPreview(pills: .none) {
            TurnEditsScenarioView(turn.scenario) {
                VStack(spacing: selected == nil ? 18 : 8) {
                    HStack(spacing: 7) {
                        Text("\(turn.files.count) files").scaledFont(.headline)
                        turn.counts.scaledFont(.callout.weight(.semibold))
                        Spacer()
                        HStack(spacing: 5) {
                            Text("All changes")
                            Image(systemName: "chevron.right").scaledFont(.caption.weight(.bold))
                        }
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(.tint)
                    }
                    HStack(spacing: 0) {
                        ForEach(Array(areas.enumerated()), id: \.element.id) { index, area in
                            VStack(spacing: 5) {
                                ZStack {
                                    HStack(spacing: 0) {
                                        Rectangle().fill(.separator).opacity(index == 0 ? 0 : 1)
                                        Rectangle().fill(.separator).opacity(index == areas.count - 1 ? 0 : 1)
                                    }
                                    .frame(height: 1)
                                    Image(systemName: area.icon)
                                        .scaledFont(.body.weight(.medium))
                                        .frame(width: 42, height: 42)
                                        .foregroundStyle(index == selected ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                                        .background(.tint.opacity(index == selected ? 1 : 0.12), in: .circle)
                                        .background(.background, in: .circle)
                                        .overlay(alignment: .topTrailing) {
                                            if areas.count > 2 {
                                                Text("\(area.files.count)")
                                                    .scaledFont(.caption2.weight(.bold))
                                                    .foregroundStyle(.background)
                                                    .frame(width: 18, height: 18)
                                                    .background(.primary, in: .circle)
                                                    .overlay { Circle().stroke(.background, lineWidth: 1.5) }
                                                    .offset(x: 4, y: -2)
                                            }
                                        }
                                }
                                Text(area.label).scaledFont(.footnote.weight(.medium))
                                    .foregroundStyle(index == selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                if selected == nil {
                                    DiffCounts(additions: area.files.reduce(0) { $0 + $1.added },
                                               deletions: area.files.reduce(0) { $0 + $1.removed })
                                        .scaledFont(.caption.weight(.medium))
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    if let selected {
                        detail(areas[selected])
                    }
                }
                .padding(.top, selected == nil ? 22 : 14)
                .padding(.bottom, selected == nil ? 12 : -26)
            }
        }
    }

    private func detail(_ area: Area) -> some View {
        VStack(spacing: 0) {
            ForEach(area.files) { file in
                if file.id != area.files.first?.id { Divider() }
                HStack(spacing: 8) {
                    Text(file.name).scaledFont(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    file.counts.scaledFont(.footnote.weight(.medium))
                    Image(systemName: "chevron.right").scaledFont(.caption.weight(.bold)).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
                if area.files.count == 1 {
                    AstraPatch(file).padding(.bottom, 10)
                }
            }
        }
        .padding(.horizontal, 12)
        .themedSurface(cornerRadius: 16, fill: .subtle, stroke: .none)
    }
}

private struct AstraScrubber: View {
    let turn: AstraTurn
    let expanded: Bool

    var body: some View {
        ChatScreenPreview(pills: .none) {
            TurnEditsScenarioView(turn.scenario) {
                if expanded {
                    VStack(spacing: 8) {
                        HStack {
                            Text("Last Turn").scaledFont(.headline)
                            turn.counts.scaledFont(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.down")
                                .scaledFont(.subheadline.weight(.bold))
                                .frame(width: 32, height: 32)
                                .background(.fill.tertiary, in: .circle)
                        }
                        if turn.files.count > 3 {
                            AstraPlot(turn: turn, compact: false)
                        } else {
                            HStack(spacing: 8) {
                                ForEach(turn.files) { file in
                                    VStack(spacing: 5) {
                                        Text(file.name).scaledFont(.caption.weight(.semibold))
                                        file.counts.scaledFont(.footnote)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 58)
                                    .appContentSurface(file.id == turn.file.id ? .selected : .standard, in: .rect(cornerRadius: 14))
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(turn.files.count > 3 ? turn.file.name : turn.file.folder).scaledFont(.subheadline.weight(.semibold))
                                if turn.files.count > 3 {
                                    Text((turn.file.folder as NSString).lastPathComponent).scaledFont(.caption).foregroundStyle(.primary.opacity(0.72))
                                }
                            }
                            if turn.files.count > 3 {
                                turn.file.counts.scaledFont(.footnote.weight(.medium))
                            }
                            Spacer(minLength: 0)
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.left").opacity(turn.focus == 0 ? 0.3 : 1)
                                Text("\(turn.focus + 1)/\(turn.files.count)").monospacedDigit()
                                Image(systemName: "chevron.right")
                            }
                            .scaledFont(.footnote.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background(.fill.tertiary, in: .capsule)
                        }
                        AstraPatch(turn.file).padding(.vertical, -4)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .appGlass(in: .rect(cornerRadius: 28))
                    .padding(.top, 14)
                    .padding(.bottom, -32)
                } else {
                    StatusPill(action: {}) {
                        HStack(spacing: 8) {
                            AstraPlot(turn: turn, compact: true)
                            Text("\(turn.files.count) files")
                            turn.counts
                            Image(systemName: "chevron.up").scaledFont(.caption.weight(.bold)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 12)
                    .padding(.bottom, -32)
                }
            }
        }
    }
}

private struct AstraPlot: View {
    let turn: AstraTurn
    let compact: Bool

    var body: some View {
        let scale = min((compact ? 14.0 : 30.0) / Double(turn.files.map(\.added).max() ?? 1),
                        (compact ? 6.0 : 15.0) / Double(turn.files.map(\.removed).max() ?? 1))
        let barWidth: CGFloat = compact ? 2 : 10
        HStack(spacing: compact ? 1 : 2) {
            ForEach(turn.files) { file in
                let selected = !compact && file.id == turn.file.id
                AstraBars(file: file, scale: scale, width: barWidth, compact: compact)
                    .opacity(selected || compact ? 1 : 0.65)
                    .frame(maxWidth: compact ? nil : .infinity)
                    .padding(.vertical, compact ? 0 : 3)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(.primary.opacity(0.13))
                                .stroke(.primary, lineWidth: 1.5)
                        }
                    }
            }
        }
        .background {
            if !compact {
                Rectangle().fill(.primary.opacity(0.3)).frame(height: 1).offset(y: 7.5)
            }
        }
    }
}

private struct AstraBars: View {
    let file: AstraFile
    let scale: Double
    let width: CGFloat
    let compact: Bool

    var body: some View {
        VStack(spacing: compact ? 1 : 3) {
            RoundedRectangle(cornerRadius: compact ? 1 : 2)
                .fill(DiffPalette.added)
                .frame(width: width, height: scale * Double(file.added))
                .frame(height: compact ? 14 : 30, alignment: .bottom)
            RoundedRectangle(cornerRadius: compact ? 1 : 2)
                .fill(DiffPalette.removed)
                .frame(width: width, height: scale * Double(file.removed))
                .frame(height: compact ? 6 : 15, alignment: .top)
        }
    }
}

private struct AstraDeck: View {
    let turn: AstraTurn
    let reading: Bool
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    var body: some View {
        ChatScreenPreview(pills: .none) {
            TurnEditsScenarioView(turn.scenario) {
                if reading {
                    Color.clear.frame(height: 286)
                } else {
                    HStack(spacing: 12) {
                        AstraPages(many: turn.files.count > 2)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Text("\(turn.files.count) files").scaledFont(.headline)
                                turn.counts.scaledFont(.callout.weight(.semibold))
                            }
                            .fixedSize()
                            if turn.focus > 0 {
                                Text("\(turn.focus) of \(turn.files.count) reviewed")
                                    .scaledFont(.footnote).foregroundStyle(.secondary)
                                ProgressView(value: Double(turn.focus), total: Double(turn.files.count))
                                    .frame(width: 132)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(turn.focus > 0 ? "Resume" : "Review")
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(.tint)
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .background(.tint.opacity(0.13), in: .capsule)
                    }
                    .padding(.top, 14)
                    .padding(.bottom, -26)
                    .padding(.horizontal, 4)
                }
            }
        }
        .overlay {
            if reading { Color.black.opacity(0.18).ignoresSafeArea() }
        }
        .overlay(alignment: .bottom) {
            if reading {
                AstraReader(turn: turn)
                    .tint(theme.theme.colors.accentTint)
                    .environment(theme)
            }
        }
    }
}

private struct AstraPages: View {
    let many: Bool

    var body: some View {
        ZStack {
            if many {
                page.rotationEffect(.degrees(-18)).offset(x: -9, y: -4)
            }
            page.rotationEffect(.degrees(-8)).offset(x: -3, y: -3)
            page.rotationEffect(.degrees(6)).offset(x: 4, y: 1)
        }
        .padding(.leading, 10)
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 4) {
            mark(.secondary.opacity(0.6), 17)
            mark(.secondary.opacity(0.4), 28)
            mark(DiffPalette.removed, 21)
            mark(DiffPalette.added, 25)
            mark(DiffPalette.added, 16)
            mark(.secondary.opacity(0.4), 20)
        }
        .frame(width: 44, height: 58)
        .background(.background, in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).stroke(.primary.opacity(0.16), lineWidth: 0.6) }
        .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
    }

    private func mark(_ color: Color, _ width: CGFloat) -> some View {
        Capsule().fill(color).frame(width: width, height: 2.5)
    }
}

private struct AstraReader: View {
    let turn: AstraTurn

    var body: some View {
        VStack(spacing: 16) {
            Capsule().fill(.tertiary).frame(width: 36, height: 5)
            HStack {
                Image(systemName: "xmark")
                    .scaledFont(.body.weight(.medium))
                    .frame(width: 44, height: 44)
                    .appGlass(in: .circle)
                Spacer()
                VStack(spacing: 3) {
                    Text("Review Changes").scaledFont(.headline)
                    HStack(spacing: 6) {
                        Text("\(turn.files.count) files").foregroundStyle(.secondary)
                        turn.counts
                    }
                    .scaledFont(.subheadline.weight(.medium))
                }
                Spacer()
                Image(systemName: "list.bullet")
                    .scaledFont(.body.weight(.medium))
                    .frame(width: 44, height: 44)
                    .appGlass(in: .circle)
            }
            HStack(spacing: 4) {
                ForEach(Array(turn.files.enumerated()), id: \.element.id) { index, _ in
                    Capsule()
                        .fill(index < turn.focus ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                        .frame(height: 5)
                        .overlay {
                            if index == turn.focus { Capsule().stroke(.tint, lineWidth: 1.5) }
                        }
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(turn.file.folder).scaledFont(.footnote).foregroundStyle(.secondary)
                        Text(turn.file.name).scaledFont(.headline)
                    }
                    Spacer()
                    turn.file.counts.scaledFont(.callout.weight(.semibold))
                }
                AstraPatch(turn.file)
                HStack {
                    Label("Comment", systemImage: "text.bubble")
                        .foregroundStyle(.tint)
                    Spacer()
                    Text("File \(turn.focus + 1) of \(turn.files.count)").foregroundStyle(.secondary)
                }
                .scaledFont(.subheadline.weight(.medium))
            }
            .padding(16)
            .background(.background, in: .rect(cornerRadius: 22))
            .shadow(color: .black.opacity(0.07), radius: 5, y: 2)
            .background {
                RoundedRectangle(cornerRadius: 22).fill(.background).padding(.horizontal, 12).offset(y: 8)
            }
            .padding(.bottom, 8)
            HStack(spacing: 12) {
                Image(systemName: "chevron.left").opacity(turn.focus == 0 ? 0.3 : 1)
                    .frame(width: 46, height: 46).appGlass(in: .circle)
                Label("Mark Reviewed", systemImage: "checkmark")
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(.white)
                    .background(.tint, in: .capsule)
                Image(systemName: "chevron.right").frame(width: 46, height: 46).appGlass(in: .circle)
            }
            .scaledFont(.body.weight(.semibold))
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .background(Color.appSecondarySystemBackground, in: .rect(cornerRadius: 38))
        .padding(.horizontal, 8)
        .padding(.bottom, -20)
    }
}

#Preview("1 · Overview") {
    AstraMap(turn: .large, selected: nil)
}

#Preview("1 · Web") {
    AstraMap(turn: .large, selected: 3)
}

#Preview("1 · Height") {
    AstraMap(turn: .small, selected: 1)
}

#Preview("2 · Overview") {
    AstraScrubber(turn: .large, expanded: false)
}

#Preview("2 · Selected file") {
    AstraScrubber(turn: .large, expanded: true)
}

#Preview("2 · Two files") {
    AstraScrubber(turn: .small, expanded: true)
}

#Preview("3 · Start review") {
    AstraDeck(turn: .small, reading: false)
}

#Preview("3 · Resume review") {
    AstraDeck(turn: .large, reading: false)
}

#Preview("3 · Reviewing") {
    AstraDeck(turn: .small, reading: true)
}
#endif
