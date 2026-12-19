#if DEBUG
import SwiftUI

private struct EditedFile: Identifiable {
    enum Kind { case added, modified, deleted }

    let path: String
    let kind: Kind
    let additions: Int
    let deletions: Int
    let rows: [DiffRow]

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var area: String { path.split(separator: "/").first.map(String.init) ?? path }
}

private struct FileGroup: Identifiable {
    let name: String
    let files: [EditedFile]

    var id: String { name }
    var additions: Int { files.reduce(0) { $0 + $1.additions } }
    var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
}

private struct EditedTurn {
    let files: [EditedFile]

    var additions: Int { files.reduce(0) { $0 + $1.additions } }
    var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    var mostAdded: Int { max(files.map(\.additions).max() ?? 0, 1) }
    var mostDeleted: Int { files.map(\.deletions).max() ?? 0 }

    var areas: [FileGroup] {
        var order: [String] = []
        var members: [String: [EditedFile]] = [:]
        for file in files {
            if members[file.area] == nil { order.append(file.area) }
            members[file.area, default: []].append(file)
        }
        return order.map { FileGroup(name: $0, files: members[$0] ?? []) }
    }

    func index(of name: String) -> Int {
        guard let index = files.firstIndex(where: { $0.name == name }) else {
            preconditionFailure("The scenario has no file named \(name)")
        }
        return index
    }

    init(_ turn: TurnEditsScenarioTurn) {
        let root = PreviewFixtures.workingDirectory + "/"
        var parts: [(path: String, kind: EditedFile.Kind, patch: ChangeSnapshot.File)] = []
        for change in turn.changes {
            let path = change.path.hasPrefix(root) ? String(change.path.dropFirst(root.count)) : change.path
            let body = change.diff ?? ""
            var content = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if content.last?.isEmpty == true { content.removeLast() }
            let header = "diff --git a/\(path) b/\(path)\n"
            switch change.kind {
            case .add:
                let patch = header + "new file mode 100644\n--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1,\(content.count) @@\n"
                    + content.map { "+" + $0 }.joined(separator: "\n") + "\n"
                parts.append((path, .added, ChangeSnapshot.File(patch: patch, additions: content.count, deletions: 0,
                                                                omitted: nil, replacedInvalidUtf8: false)))
            case .delete:
                let patch = header + "deleted file mode 100644\n--- a/\(path)\n+++ /dev/null\n@@ -1,\(content.count) +0,0 @@\n"
                    + content.map { "-" + $0 }.joined(separator: "\n") + "\n"
                parts.append((path, .deleted, ChangeSnapshot.File(patch: patch, additions: 0, deletions: content.count,
                                                                  omitted: nil, replacedInvalidUtf8: false)))
            case .update:
                let hunks = content.drop { !$0.hasPrefix("@@") }.dropFirst().filter { !$0.hasPrefix("@@") }
                let patch = header + "--- a/\(path)\n+++ b/\(path)\n" + content.joined(separator: "\n") + "\n"
                parts.append((path, .modified, ChangeSnapshot.File(
                    patch: patch, additions: hunks.count { $0.hasPrefix("+") }, deletions: hunks.count { $0.hasPrefix("-") },
                    omitted: nil, replacedInvalidUtf8: false)))
            }
        }
        let review = ChangeReviewPreparation.review(of: ChangeSnapshot(
            source: .uncommitted, root: PreviewFixtures.workingDirectory, branch: nil, base: nil, capturedAtMs: 0,
            files: parts.map(\.patch), unlistedFiles: 0, complete: true), revision: 1)
        guard review.files.count == parts.count else { preconditionFailure("The scenario's diffs did not all prepare") }
        files = zip(parts, review.files).map { part, reviewed in
            EditedFile(path: part.path, kind: part.kind, additions: part.patch.additions, deletions: part.patch.deletions,
                       rows: reviewed.rows)
        }
    }

    static let large = EditedTurn(TurnEditsScenario.large)
    static let small = EditedTurn(TurnEditsScenario.small)
}

private struct KindBadge: View {
    let kind: EditedFile.Kind

    var body: some View {
        Text(letter)
            .scaledFont(.caption2.weight(.bold).monospaced())
            .foregroundStyle(.secondary)
            .scaledFrame(width: 18, height: 18)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel(label)
    }

    private var letter: String {
        switch kind {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        }
    }

    private var label: String {
        switch kind {
        case .added: "New file"
        case .modified: "Edited"
        case .deleted: "Deleted"
        }
    }
}

private struct StartsArea: LayoutValueKey {
    static let defaultValue = false
}

private struct ColumnsLayout: Layout {
    var spacing: CGFloat = 3
    var areaSpacing: CGFloat = 10
    var widest: CGFloat = 26

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? 300, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let breaks = subviews.dropFirst().count { $0[StartsArea.self] }
        let gaps = CGFloat(max(subviews.count - 1 - breaks, 0)) * spacing + CGFloat(breaks) * areaSpacing
        let width = min((bounds.width - gaps) / CGFloat(max(subviews.count, 1)), widest)
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            if index > 0 { x += subview[StartsArea.self] ? areaSpacing : spacing }
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

private struct ColumnChart: View {
    let turn: EditedTurn
    var current: Int?
    var rise: CGFloat = 30

    var body: some View {
        let fall = turn.mostDeleted == 0 ? 0 : max(rise * CGFloat(turn.mostDeleted) / CGFloat(turn.mostAdded), 6)
        ColumnsLayout {
            ForEach(Array(turn.files.enumerated()), id: \.element.id) { index, file in
                column(file, fall: fall)
                    .background {
                        if index == current {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(.tint.opacity(0.22))
                                .padding(.horizontal, -3)
                                .padding(.vertical, -5)
                        }
                    }
                    .layoutValue(key: StartsArea.self, value: index > 0 && turn.files[index - 1].area != file.area)
            }
        }
        .frame(height: rise + 1 + fall)
        .background(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.18)).frame(height: 1).offset(y: rise)
        }
        .accessibilityHidden(true)
    }

    private func column(_ file: EditedFile, fall: CGFloat) -> some View {
        VStack(spacing: 1) {
            bar(DiffPalette.added, lines: file.additions, room: rise, edge: .bottom)
            if fall > 0 { bar(DiffPalette.removed, lines: file.deletions, room: fall, edge: .top) }
        }
    }

    private func bar(_ color: Color, lines: Int, room: CGFloat, edge: Alignment) -> some View {
        let height = lines == 0 ? 0 : max(rise * CGFloat(lines) / CGFloat(turn.mostAdded), 3)
        return color
            .frame(height: min(height, room))
            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
            .frame(height: room, alignment: edge)
    }
}

private struct SplitBar: View {
    let file: EditedFile
    let turn: EditedTurn
    var reach: CGFloat = 48

    var body: some View {
        let unit = reach / CGFloat(turn.mostAdded)
        HStack(spacing: 1) {
            bar(DiffPalette.removed, width: CGFloat(file.deletions) * unit)
                .frame(width: CGFloat(turn.mostDeleted) * unit, alignment: .trailing)
            Rectangle().fill(Color.primary.opacity(0.2)).frame(width: 1, height: 14)
            bar(DiffPalette.added, width: CGFloat(file.additions) * unit)
                .frame(width: reach, alignment: .leading)
        }
        .accessibilityHidden(true)
    }

    private func bar(_ color: Color, width: CGFloat) -> some View {
        color
            .frame(width: width == 0 ? 0 : max(width, 3), height: 8)
            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
    }
}

private struct FileLine: View {
    let file: EditedFile
    let turn: EditedTurn
    var isCurrent = false
    var height: CGFloat = 30

    var body: some View {
        HStack(spacing: 10) {
            SplitBar(file: file, turn: turn)
            KindBadge(kind: file.kind)
            Text(file.name)
                .scaledFont(.footnote.weight(isCurrent ? .semibold : .regular))
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 6)
            DiffCounts(additions: file.additions, deletions: file.deletions)
                .scaledFont(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .frame(height: height)
        .background {
            if isCurrent {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.tint.opacity(0.16))
            }
        }
    }
}

private struct DeckToken: View {
    let turn: EditedTurn

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                DiffCounts(additions: turn.additions, deletions: turn.deletions)
                    .scaledFont(.headline)
                FileCount(files: turn.files.count)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            if turn.files.count > 3 {
                ColumnChart(turn: turn)
                Text(kinds)
                    .scaledFont(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(turn.files) { FileLine(file: $0, turn: turn).padding(.horizontal, -10) }
                }
            }
        }
        .padding(14)
        .background(Color.appSystemBackground, in: shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6) }
    }

    private var kinds: String {
        let counts: [(EditedFile.Kind, String)] = [(.added, "new"), (.modified, "edited"), (.deleted, "deleted")]
        return counts.compactMap { kind, word in
            let count = turn.files.count { $0.kind == kind }
            return count > 0 ? "\(count) \(word)" : nil
        }.joined(separator: " · ")
    }
}

private struct CodeView: View {
    let file: EditedFile
    private let rowHeight: CGFloat = 19
    private let characterWidth: CGFloat = 7.23

    var body: some View {
        let digits = String(file.rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
        let lines = file.rows.filter(isLine)
        let dedent = lines.filter { !$0.plain.trimmingCharacters(in: .whitespaces).isEmpty }.map(\.indent).min() ?? 0
        let longest = lines.map { CGFloat($0.indent - dedent + $0.text.characters.count) }.max() ?? 0
        GeometryReader { proxy in
            let gutter = CGFloat(digits) * characterWidth + (file.kind == .modified ? 26 : 18)
            let viewport = proxy.size.width - gutter
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(file.rows) { gutterCell($0) }
                }
                .frame(width: gutter)
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(file.rows) { codeCell($0, dedent: dedent, viewport: viewport) }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .scrollIndicators(.hidden)
                .mask {
                    HStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: longest * characterWidth + 22 > viewport ? 22 : 0)
                    }
                }
            }
        }
        .frame(height: CGFloat(file.rows.count) * rowHeight)
        .scaledFont(.system(size: 12, design: .monospaced))
    }

    private func isLine(_ row: DiffRow) -> Bool {
        if case .line = row.kind { return true }
        return false
    }

    private func gutterTint(_ kind: DiffLine.Kind) -> Color {
        switch file.kind {
        case .added: DiffPalette.line(.addition)
        case .deleted: DiffPalette.line(.deletion)
        case .modified: DiffPalette.gutter(kind)
        }
    }

    @ViewBuilder private func gutterCell(_ row: DiffRow) -> some View {
        switch row.kind {
        case .gap:
            Image(systemName: "ellipsis")
                .scaledFont(TypeMetrics.symbol(11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight)
                .background(Color.primary.opacity(0.04))
        case .line(let kind):
            HStack(spacing: 4) {
                Text((kind == .deletion ? row.oldNumber : row.newNumber).map(String.init) ?? "")
                    .foregroundStyle(.tertiary)
                if file.kind == .modified {
                    Text(marker(kind))
                        .foregroundStyle(kind == .addition ? DiffPalette.added : kind == .deletion ? DiffPalette.removed : .clear)
                }
            }
            .lineLimit(1)
            .padding(.trailing, 6)
            .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .trailing)
            .background(gutterTint(kind))
        }
    }

    @ViewBuilder private func codeCell(_ row: DiffRow, dedent: Int, viewport: CGFloat) -> some View {
        Group {
            switch row.kind {
            case .gap(let hidden, _):
                Text(hidden.map { $0 == 1 ? "1 unchanged line" : "\($0) unchanged lines" } ?? "Unchanged lines")
                    .foregroundStyle(.secondary)
            case .line:
                Text(indented(row, by: max(row.indent - dedent, 0)))
                    .opacity(file.kind == .deleted ? 0.55 : 1)
            }
        }
        .lineLimit(1)
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(minWidth: viewport, maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
        .background(background(row))
    }

    private func background(_ row: DiffRow) -> Color {
        switch row.kind {
        case .gap: Color.primary.opacity(0.04)
        case .line(let kind): file.kind == .modified ? DiffPalette.line(kind) : .clear
        }
    }

    private func indented(_ row: DiffRow, by spaces: Int) -> AttributedString {
        var text = AttributedString(String(repeating: " ", count: spaces))
        text.append(row.text)
        return text
    }

    private func marker(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .addition: "+"
        case .deletion: "−"
        case .context: " "
        }
    }
}

private struct DeckCard: View {
    let file: EditedFile

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                KindBadge(kind: file.kind)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .scaledFont(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(file.folder)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .layoutPriority(1)
                Spacer(minLength: 6)
                DiffCounts(additions: file.additions, deletions: file.deletions)
                    .scaledFont(.footnote.weight(.semibold))
                    .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            Divider()
            ScrollView {
                CodeView(file: file)
                    .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.appSystemBackground)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6) }
    }
}

private struct DeckSheet: View {
    let turn: EditedTurn
    let current: Int
    let showsOverview: Bool

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(.tertiary)
                .frame(width: 36, height: 5)
                .padding(.top, 7)
                .padding(.bottom, 4)
            topBar
                .padding(.horizontal, 14)
            if showsOverview {
                overview
                    .padding(.top, 12)
                    .padding(.horizontal, 14)
            } else {
                ColumnChart(turn: turn, current: current, rise: 26)
                    .padding(.horizontal, 26)
                    .padding(.top, 14)
                pager
                    .padding(.top, 16)
                bottomBar
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var topBar: some View {
        HStack {
            GlassCircleButton(systemImage: "xmark", feedback: nil) {}
            Spacer()
            VStack(spacing: 2) {
                HStack(spacing: 6) {
                    DiffCounts(additions: turn.additions, deletions: turn.deletions)
                        .scaledFont(.headline)
                    FileCount(files: turn.files.count)
                        .scaledFont(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !showsOverview {
                    Text("File \(current + 1) of \(turn.files.count)")
                        .scaledFont(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            GlassCircleButton(systemImage: showsOverview ? "rectangle.stack" : "list.bullet", feedback: nil) {}
        }
    }

    private var pager: some View {
        GeometryReader { proxy in
            let peek: CGFloat = 8
            let gap: CGFloat = 8
            let width = proxy.size.width - 2 * (peek + gap)
            HStack(alignment: .top, spacing: gap) {
                card(current - 1)
                    .frame(width: width, height: proxy.size.height)
                    .scaleEffect(0.94, anchor: .trailing)
                    .opacity(0.55)
                card(current)
                    .frame(width: width, height: proxy.size.height)
                card(current + 1)
                    .frame(width: width, height: proxy.size.height)
                    .scaleEffect(0.94, anchor: .leading)
                    .opacity(0.55)
            }
            .offset(x: peek + gap - (width + gap))
        }
    }

    @ViewBuilder private func card(_ index: Int) -> some View {
        if turn.files.indices.contains(index) {
            DeckCard(file: turn.files[index])
        } else {
            Color.clear
        }
    }

    private var bottomBar: some View {
        let next = turn.files.indices.contains(current + 1) ? turn.files[current + 1].name : nil
        return HStack(spacing: 12) {
            GlassCircleButton(systemImage: "chevron.left", feedback: nil) {}
            Spacer(minLength: 0)
            if let next {
                Text("Next: \(next)")
                    .scaledFont(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            GlassCircleButton(systemImage: "chevron.right", feedback: nil) {}
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(turn.areas) { area in
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .scaledFont(TypeMetrics.symbol(12, weight: .semibold))
                    Text(area.name)
                        .scaledFont(.footnote.weight(.semibold))
                    FileCount(files: area.files.count)
                        .scaledFont(.caption)
                    Spacer(minLength: 6)
                    DiffCounts(additions: area.additions, deletions: area.deletions)
                        .scaledFont(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.top, area.id == turn.areas.first?.id ? 2 : 10)
                .padding(.bottom, 2)
                ForEach(area.files) { file in
                    FileLine(file: file, turn: turn, isCurrent: file.id == turn.files[current].id, height: 26)
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(Color.appSystemBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct DeckScreen: View {
    enum Detent { case medium, large }

    let turn: EditedTurn
    let current: Int
    let detent: Detent
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    var body: some View {
        ChatScreenPreview(pills: .none) {
            TurnEditsScenarioView(TurnEditsScenario.large) { DeckToken(turn: turn) }
        }
        .overlay {
            if detent == .large { Color.black.opacity(0.28).ignoresSafeArea() }
        }
        .overlay(alignment: .bottom) {
            sheet
                .tint(theme.theme.colors.accentTint)
                .environment(theme)
        }
    }

    @ViewBuilder private var sheet: some View {
        switch detent {
        case .medium:
            let shape = RoundedRectangle(cornerRadius: 40, style: .continuous)
            DeckSheet(turn: turn, current: current, showsOverview: false)
                .frame(height: 470)
                .clipShape(shape)
                .appGlass(in: shape)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
                .ignoresSafeArea(edges: .bottom)
        case .large:
            DeckSheet(turn: turn, current: current, showsOverview: true)
                .padding(.bottom, 34)
                .background(Color.appSecondarySystemBackground,
                            in: UnevenRoundedRectangle(topLeadingRadius: 38, topTrailingRadius: 38, style: .continuous))
                .padding(.top, 46)
                .ignoresSafeArea()
        }
    }
}

#Preview("1 · Large turn at rest") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) { DeckToken(turn: .large) }
    }
}

#Preview("2 · Small turn at rest") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) { DeckToken(turn: .small) }
    }
}

#Preview("3 · Large turn · overview") {
    DeckScreen(turn: .large, current: EditedTurn.large.index(of: "GatewayMethods.swift"), detent: .large)
}

#Preview("4 · Large turn · file diff") {
    DeckScreen(turn: .large, current: EditedTurn.large.index(of: "GatewayMethods.swift"), detent: .medium)
}
#endif
