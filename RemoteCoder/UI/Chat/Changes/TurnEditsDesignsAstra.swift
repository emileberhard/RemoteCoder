#if DEBUG
import SwiftUI

private struct AstraFile: Identifiable {
    let path: String
    let added: Int
    let removed: Int

    init(_ change: CodexAppServerV2.FileUpdateChange) {
        path = String(change.path.dropFirst(PreviewFixtures.workingDirectory.count + 1))
        guard let counts = EditPreview(change).counts else { preconditionFailure() }
        added = counts.additions
        removed = counts.deletions
    }

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var area: String { (path as NSString).pathComponents[0] }
    var counts: some View { DiffCounts(additions: added, deletions: removed) }
}

private struct AstraTurn {
    let scenario: TurnEditsScenarioTurn
    let files: [AstraFile]
    let totals: ChangeTotals.Lines
    let reviewed: Int

    init(_ scenario: TurnEditsScenarioTurn, reviewed: Int) {
        self.scenario = scenario
        files = scenario.changes.map(AstraFile.init)
        guard let lines = scenario.edits.totals.lines else { preconditionFailure() }
        totals = lines
        self.reviewed = reviewed
    }

    var next: AstraFile { files[reviewed] }
    var counts: some View { DiffCounts(additions: totals.additions, deletions: totals.deletions) }
    var done: Set<String> { Set(files.prefix(reviewed).map(\.path)) }
    var areas: [String] {
        files.reduce(into: []) { if !$0.contains($1.area) { $0.append($1.area) } }
    }

    static let large = AstraTurn(TurnEditsScenario.large, reviewed: 11)
    static let small = AstraTurn(TurnEditsScenario.small, reviewed: 0)
}

private struct AstraDeck: View {
    enum Surface {
        case chat, overview, diff
    }

    let turn: AstraTurn
    let surface: Surface
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    var body: some View {
        ChatScreenPreview(pills: .none) {
            TurnEditsScenarioView(turn.scenario) {
                if turn.files.count <= 3 {
                    AstraSmallTurn(turn: turn)
                } else {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Text("\(turn.files.count) files")
                            Image(systemName: "chevron.right").scaledFont(.caption.weight(.bold)).foregroundStyle(.secondary)
                        }
                        .scaledFont(.headline)
                        .frame(minHeight: 44)
                        turn.counts.scaledFont(.headline)
                        Spacer(minLength: 0)
                        AstraResume(turn: turn)
                    }
                    .padding(.bottom, -32)
                }
            }
        }
        .overlay {
            if surface != .chat { Color.black.opacity(0.2).ignoresSafeArea() }
        }
        .overlay(alignment: .bottom) {
            if surface != .chat {
                VStack(spacing: 10) {
                    Capsule().fill(.tertiary).frame(width: 36, height: 5)
                    HStack(spacing: 8) {
                        if surface == .diff {
                            Image(systemName: "list.bullet")
                                .foregroundStyle(.tint)
                                .frame(width: 24)
                        }
                        Text("\(turn.files.count) files").scaledFont(.headline)
                        turn.counts.scaledFont(.callout.weight(.semibold))
                        Spacer()
                        if surface == .overview {
                            Text("\(turn.reviewed) reviewed")
                                .scaledFont(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "xmark")
                            .scaledFont(.subheadline.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .appGlass(in: .circle)
                            .frame(width: 44, height: 44)
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, -4)
                    if surface == .overview {
                        AstraOverview(turn: turn)
                    } else {
                        AstraReader(turn: turn)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 18)
                .background(Color.appSecondarySystemBackground, in: .rect(cornerRadius: 38))
                .padding(.horizontal, 6)
                .padding(.bottom, -20)
                .tint(theme.theme.colors.accentTint)
                .environment(theme)
            }
        }
    }
}

private struct AstraResume: View {
    let turn: AstraTurn

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                Circle().stroke(.tint.opacity(0.18), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: CGFloat(turn.reviewed) / CGFloat(turn.files.count))
                    .stroke(.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "checkmark").scaledFont(.caption2.bold())
            }
            .frame(width: 23, height: 23)
            VStack(alignment: .leading, spacing: 1) {
                Text("Resume").scaledFont(.subheadline.weight(.semibold))
                Text("\(turn.reviewed) of \(turn.files.count) reviewed")
                    .scaledFont(.caption)
                    .foregroundStyle(Color.primary.opacity(0.74))
            }
        }
        .fixedSize()
        .foregroundStyle(.tint)
        .padding(.horizontal, 15)
        .frame(height: 46)
        .background(.tint.opacity(0.11), in: .capsule)
    }
}

private struct AstraSmallTurn: View {
    let turn: AstraTurn

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Text("\(turn.files.count) files")
                turn.counts
            }
            .scaledFont(.headline)
            VStack(spacing: 0) {
                ForEach(turn.files) { file in
                    if file.id != turn.files.first?.id { Divider().padding(.leading, 40) }
                    HStack(spacing: 10) {
                        Image(systemName: "swift").foregroundStyle(.secondary)
                        Text(file.name).scaledFont(.subheadline.weight(.medium))
                        Spacer(minLength: 0)
                        file.counts.scaledFont(.footnote.weight(.medium))
                        Image(systemName: "chevron.right").scaledFont(.caption.bold()).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 50)
                }
            }
            .themedSurface(cornerRadius: 18, fill: .subtle, stroke: .none)
        }
    }
}

private struct AstraOverview: View {
    let turn: AstraTurn

    var body: some View {
        VStack(spacing: 10) {
            ForEach(turn.areas, id: \.self) { area in
                let files = turn.files.filter { $0.area == area }
                let open = area == turn.next.area
                let complete = files.allSatisfy { turn.done.contains($0.path) }
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .scaledFont(.caption.bold()).foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(area).scaledFont(.callout.weight(.semibold))
                        Text("\(files.count)").scaledFont(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if complete {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                        }
                        DiffCounts(additions: files.reduce(0) { $0 + $1.added },
                                   deletions: files.reduce(0) { $0 + $1.removed })
                            .scaledFont(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 48)
                    if open {
                        ForEach(files) { file in
                            let done = turn.done.contains(file.path)
                            Divider().padding(.leading, 40)
                            HStack(spacing: 8) {
                                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(done ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                Text(file.name)
                                    .scaledFont(.subheadline.weight(done ? .regular : .semibold))
                                Spacer(minLength: 0)
                                file.counts.scaledFont(.footnote.weight(.medium))
                                Image(systemName: "chevron.right").scaledFont(.caption.bold()).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 46)
                            .padding(.horizontal, 14)
                            .background { Rectangle().fill(.tint.opacity(done ? 0 : 0.09)) }
                        }
                    }
                }
                .background { Rectangle().fill(.background) }
                .clipShape(RoundedRectangle(cornerRadius: 18))
            }
        }
    }
}

private struct AstraReader: View {
    let turn: AstraTurn
    let section: String
    let lines: [DiffLine]

    init(turn: AstraTurn) {
        self.turn = turn
        let change = turn.scenario.changes[turn.reviewed]
        guard let patch = change.diff, let hunk = UnifiedDiff.parse(ChangeSnapshot.File(
            patch: patch, additions: turn.next.added, deletions: turn.next.removed,
            omitted: nil, replacedInvalidUtf8: false)).hunks.first else { preconditionFailure() }
        section = hunk.section
        let indent = hunk.lines.filter { !$0.text.isEmpty }.map { $0.text.prefix(while: { $0 == " " }).count }.min() ?? 0
        lines = hunk.lines.map {
            DiffLine(kind: $0.kind, text: String($0.text.dropFirst(indent)),
                     oldNumber: $0.oldNumber, newNumber: $0.newNumber)
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 4) {
                ForEach(Array(turn.files.enumerated()), id: \.element.id) { index, _ in
                    Capsule()
                        .fill(index < turn.reviewed ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                        .frame(height: 5)
                        .overlay {
                            if index == turn.reviewed { Capsule().stroke(.tint, lineWidth: 1.5) }
                        }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(turn.next.folder).scaledFont(.footnote).foregroundStyle(.secondary)
                        Text(turn.next.name).scaledFont(.headline)
                    }
                    Spacer()
                    turn.next.counts.scaledFont(.callout.weight(.semibold))
                }
                .padding(16)
                Divider()
                Text(section)
                    .scaledFont(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(12)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    AstraCodeLine(line: line)
                }
                HStack {
                    Text("File \(turn.reviewed + 1) of \(turn.files.count)").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(turn.reviewed) reviewed").foregroundStyle(.secondary)
                }
                .scaledFont(.footnote.weight(.medium))
                .padding(16)
            }
            .background(.background, in: .rect(cornerRadius: 22))
            .shadow(color: .black.opacity(0.07), radius: 5, y: 2)
            .background {
                RoundedRectangle(cornerRadius: 22).fill(.background).padding(.horizontal, 12).offset(y: 8)
            }
            .padding(.bottom, 8)
            HStack(spacing: 12) {
                Image(systemName: "chevron.left").frame(width: 46, height: 46).appGlass(in: .circle)
                Label("Mark Reviewed", systemImage: "checkmark")
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(.white)
                    .background(.tint, in: .capsule)
                Image(systemName: "chevron.right").frame(width: 46, height: 46).appGlass(in: .circle)
            }
            .scaledFont(.body.weight(.semibold))
        }
    }
}

private struct AstraCodeLine: View {
    let line: DiffLine

    var body: some View {
        let deleted = line.kind == .deletion
        let number = deleted ? line.oldNumber : line.newNumber
        HStack(alignment: .top, spacing: 0) {
            Text(number.map(String.init) ?? "")
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
                .frame(width: 40)
                .frame(maxHeight: .infinity, alignment: .top)
                .background { Rectangle().fill(DiffPalette.gutter(line.kind)) }
            Text(line.kind == .context ? " " : deleted ? "−" : "+")
                .foregroundStyle(deleted ? DiffPalette.removed : DiffPalette.added)
                .frame(width: 18)
                .padding(.vertical, 6)
            Text(line.text)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .padding(.trailing, 10)
        }
        .fixedSize(horizontal: false, vertical: true)
        .scaledFont(TypeMetrics.code)
        .background { Rectangle().fill(DiffPalette.line(line.kind)) }
    }
}

#Preview("1 · Large turn") {
    AstraDeck(turn: .large, surface: .chat)
}

#Preview("2 · Small turn") {
    AstraDeck(turn: .small, surface: .chat)
}

#Preview("3 · Overview") {
    AstraDeck(turn: .large, surface: .overview)
}

#Preview("4 · File diff") {
    AstraDeck(turn: .large, surface: .diff)
}
#endif
