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
    var lines: Int { additions + deletions }
}

private struct FileGroup: Identifiable {
    let name: String
    let files: [EditedFile]

    var id: String { name }
    var additions: Int { files.reduce(0) { $0 + $1.additions } }
    var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    var lines: Int { additions + deletions }
}

private struct EditedTurn {
    let files: [EditedFile]

    var additions: Int { files.reduce(0) { $0 + $1.additions } }
    var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    var areas: [FileGroup] { groups(by: \.area) }
    var largestFile: Int { files.map(\.lines).max() ?? 1 }

    func file(named name: String) -> EditedFile {
        guard let file = files.first(where: { $0.name == name }) else {
            preconditionFailure("The scenario has no file named \(name)")
        }
        return file
    }

    func area(_ name: String) -> FileGroup {
        guard let area = areas.first(where: { $0.name == name }) else {
            preconditionFailure("The scenario has no area named \(name)")
        }
        return area
    }

    private func groups(by key: (EditedFile) -> String) -> [FileGroup] {
        var order: [String] = []
        var members: [String: [EditedFile]] = [:]
        for file in files {
            let name = key(file)
            if members[name] == nil { order.append(name) }
            members[name, default: []].append(file)
        }
        return order.map { FileGroup(name: $0, files: members[$0] ?? []) }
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

private enum DiffSplit {
    static func style(additions: Int, deletions: Int, opacity: Double) -> LinearGradient {
        let total = max(additions + deletions, 1)
        let split = Double(additions) / Double(total)
        let added = DiffPalette.added.opacity(opacity)
        let removed = DiffPalette.removed.opacity(opacity)
        return LinearGradient(stops: [
            .init(color: added, location: 0), .init(color: added, location: split),
            .init(color: removed, location: split), .init(color: removed, location: 1),
        ], startPoint: .leading, endPoint: .trailing)
    }
}

private struct KindBadge: View {
    let kind: EditedFile.Kind

    var body: some View {
        let (letter, color): (String, Color) = switch kind {
        case .added: ("A", DiffPalette.added)
        case .deleted: ("D", DiffPalette.removed)
        case .modified: ("M", .blue)
        }
        Text(letter)
            .scaledFont(.caption2.weight(.bold).monospaced())
            .foregroundStyle(color)
            .scaledFrame(width: 18, height: 18)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
    }
}

private struct DiffBlock: View {
    let file: EditedFile

    var body: some View {
        let digits = String(file.rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
        VStack(alignment: .leading, spacing: 0) {
            ForEach(file.rows) { row in
                switch row.kind {
                case .gap(let hidden, let section):
                    GapRow(hidden: hidden, section: section)
                case .line(let kind):
                    DiffLineView(row: row, kind: kind, gutterDigits: digits)
                }
            }
        }
    }
}

private struct GapRow: View {
    let hidden: Int?
    let section: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "ellipsis")
                .scaledFont(TypeMetrics.symbol(11, weight: .semibold))
            if let hidden {
                Text(hidden == 1 ? "1 unchanged line" : "\(hidden) unchanged lines")
            }
            if !section.isEmpty {
                Text(section).fontDesign(.monospaced).lineLimit(1)
            }
        }
        .scaledFont(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.secondary.opacity(0.06))
    }
}

private struct FileTitle: View {
    let file: EditedFile
    var showsFolder = true

    var body: some View {
        HStack(spacing: 8) {
            KindBadge(kind: file.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if showsFolder {
                    Text(file.folder)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 6)
            DiffCounts(additions: file.additions, deletions: file.deletions)
                .scaledFont(.footnote.weight(.medium))
        }
    }
}

private struct TreemapWeight: LayoutValueKey {
    static let defaultValue: Double = 1
}

private struct TreemapLayout: Layout {
    enum Arrangement { case rows, squares }

    var arrangement = Arrangement.rows
    var spacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 120))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let outer = bounds.insetBy(dx: -spacing / 2, dy: -spacing / 2)
        let weights = subviews.map { $0[TreemapWeight.self] }
        let rects = switch arrangement {
        case .rows: Self.strips(weights, in: outer)
        case .squares: Self.squarify(weights, in: outer)
        }
        for (subview, rect) in zip(subviews, rects) {
            let tile = rect.insetBy(dx: spacing / 2, dy: spacing / 2)
            subview.place(at: tile.origin, proposal: ProposedViewSize(width: max(tile.width, 0), height: max(tile.height, 0)))
        }
    }

    static func squarify(_ weights: [Double], in rect: CGRect) -> [CGRect] {
        let total = weights.reduce(0, +)
        var result = [CGRect](repeating: .zero, count: weights.count)
        guard total > 0, rect.width > 0, rect.height > 0 else { return result }
        let scale = Double(rect.width * rect.height) / total
        let areas = weights.map { $0 * scale }
        var remaining = rect
        var row: [Int] = []

        func worst(_ row: [Int], side: Double) -> Double {
            let sum = row.reduce(0) { $0 + areas[$1] }
            let largest = row.map { areas[$0] }.max() ?? 0
            let smallest = row.map { areas[$0] }.min() ?? 0
            guard sum > 0, smallest > 0 else { return .infinity }
            return max(side * side * largest / (sum * sum), (sum * sum) / (side * side * smallest))
        }

        func place(_ row: [Int]) {
            let sum = row.reduce(0) { $0 + areas[$1] }
            if remaining.width >= remaining.height {
                let width = CGFloat(sum / Double(remaining.height))
                var y = remaining.minY
                for index in row {
                    let height = CGFloat(areas[index] / Double(width))
                    result[index] = CGRect(x: remaining.minX, y: y, width: width, height: height)
                    y += height
                }
                remaining = CGRect(x: remaining.minX + width, y: remaining.minY, width: remaining.width - width,
                                   height: remaining.height)
            } else {
                let height = CGFloat(sum / Double(remaining.width))
                var x = remaining.minX
                for index in row {
                    let width = CGFloat(areas[index] / Double(height))
                    result[index] = CGRect(x: x, y: remaining.minY, width: width, height: height)
                    x += width
                }
                remaining = CGRect(x: remaining.minX, y: remaining.minY + height, width: remaining.width,
                                   height: remaining.height - height)
            }
        }

        let order = areas.indices.sorted { areas[$0] > areas[$1] }
        var next = 0
        while next < order.count {
            let side = Double(min(remaining.width, remaining.height))
            let candidate = row + [order[next]]
            if row.isEmpty || worst(candidate, side: side) <= worst(row, side: side) {
                row = candidate
                next += 1
            } else {
                place(row)
                row = []
            }
        }
        if !row.isEmpty { place(row) }
        return result
    }

    static func strips(_ weights: [Double], in rect: CGRect) -> [CGRect] {
        let total = weights.reduce(0, +)
        var result = [CGRect](repeating: .zero, count: weights.count)
        guard total > 0, rect.width > 0, rect.height > 0 else { return result }
        let width = Double(rect.width)
        let scale = width * Double(rect.height) / total
        let areas = weights.map { $0 * scale }

        func aspect(_ row: [Int]) -> Double {
            let height = row.reduce(0) { $0 + areas[$1] } / width
            guard height > 0 else { return .infinity }
            let ratios = row.map { index -> Double in
                let tile = areas[index] / height
                return tile > 0 ? max(tile / height, height / tile) : .infinity
            }
            return ratios.reduce(0, +) / Double(ratios.count)
        }

        var rows: [[Int]] = []
        var row: [Int] = []
        for index in areas.indices.sorted(by: { areas[$0] > areas[$1] }) {
            if row.isEmpty || aspect(row + [index]) <= aspect(row) {
                row.append(index)
            } else {
                rows.append(row)
                row = [index]
            }
        }
        if !row.isEmpty { rows.append(row) }

        var y = Double(rect.minY)
        for row in rows {
            let height = row.reduce(0) { $0 + areas[$1] } / width
            var x = Double(rect.minX)
            for index in row {
                let tile = areas[index] / height
                result[index] = CGRect(x: x, y: y, width: tile, height: height)
                x += tile
            }
            y += height
        }
        return result
    }
}

private struct ProportionalRow: Layout {
    var spacing: CGFloat = 2
    var minimum: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 8))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let weights = subviews.map { $0[TreemapWeight.self] }
        let total = max(weights.reduce(0, +), 1)
        let free = bounds.width - spacing * CGFloat(max(subviews.count - 1, 0)) - minimum * CGFloat(subviews.count)
        var x = bounds.minX
        for (subview, weight) in zip(subviews, weights) {
            let width = minimum + max(free, 0) * CGFloat(weight / total)
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

private struct ChangeMap: View {
    let turn: EditedTurn
    var area: String?
    var opened: String?

    private var groupsAreas: Bool { area == nil && turn.files.count > 3 && turn.areas.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let area { breadcrumb(turn.area(area)) }
            map
                .frame(height: mapHeight)
            if let opened { peek(turn.file(named: opened)) }
        }
        .padding(12)
        .appContentSurface(.standard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.top, 10)
    }

    private var mapHeight: CGFloat {
        if groupsAreas { return 168 }
        if area != nil { return 150 }
        return 72
    }

    private var header: some View {
        HStack(spacing: 8) {
            DiffCounts(additions: turn.additions, deletions: turn.deletions)
                .scaledFont(.headline)
            FileCount(files: turn.files.count)
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .scaledFont(TypeMetrics.symbol(13, weight: .semibold))
                .foregroundStyle(.secondary)
                .scaledFrame(width: 32, height: 28)
                .accessibilityLabel("Review all changes")
        }
    }

    private func breadcrumb(_ group: FileGroup) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left").scaledFont(.caption.weight(.semibold))
                Text("All")
            }
            .foregroundStyle(.tint)
            Text("/").foregroundStyle(.tertiary)
            Text(group.name).fontWeight(.semibold)
            FileCount(files: group.files.count).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            DiffCounts(additions: group.additions, deletions: group.deletions)
        }
        .scaledFont(.footnote)
    }

    @ViewBuilder private var map: some View {
        if groupsAreas {
            TreemapLayout(spacing: 4) {
                ForEach(turn.areas) { group in
                    areaTile(group).layoutValue(key: TreemapWeight.self, value: Double(group.lines))
                }
            }
        } else {
            let files = area.map { turn.area($0).files } ?? turn.files
            TreemapLayout(spacing: 3) {
                ForEach(files) { file in
                    fileTile(file).layoutValue(key: TreemapWeight.self, value: Double(file.lines))
                }
            }
        }
    }

    private func areaTile(_ group: FileGroup) -> some View {
        TreemapLayout(arrangement: .squares, spacing: 1.5) {
            ForEach(group.files) { file in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(DiffSplit.style(additions: file.additions, deletions: file.deletions, opacity: 0.26))
                    .layoutValue(key: TreemapWeight.self, value: Double(file.lines))
            }
        }
        .padding(2)
        .overlay(alignment: .topLeading) {
            TileLabel(name: group.name, additions: group.additions, deletions: group.deletions, plated: true)
                .padding(4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .background(Color.appSubtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func fileTile(_ file: EditedFile) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return shape
            .fill(DiffSplit.style(additions: file.additions, deletions: file.deletions, opacity: 0.24))
            .overlay(alignment: .topLeading) {
                TileLabel(name: file.name, additions: file.additions, deletions: file.deletions, plated: false)
                    .padding(3)
            }
            .clipShape(shape)
            .overlay {
                if opened == file.name { shape.strokeBorder(Color.primary, lineWidth: 2) }
            }
    }

    private func peek(_ file: EditedFile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            FileTitle(file: file)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            DiffBlock(file: file)
        }
        .background(Color.appSystemBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct TileLabel: View {
    let name: String
    let additions: Int
    let deletions: Int
    let plated: Bool

    var body: some View {
        ViewThatFits {
            labeled(lines: 1)
            labeled(lines: 2)
            labeled(lines: 3)
            plate { title(lines: 1, font: .caption2) }
            plate { title(lines: 2, font: .caption2) }
            Color.clear.frame(width: 0, height: 0)
        }
    }

    private func labeled(lines: Int) -> some View {
        plate {
            VStack(alignment: .leading, spacing: 1) {
                title(lines: lines, font: .caption)
                DiffCounts(additions: additions, deletions: deletions).scaledFont(.caption2.weight(.medium))
            }
        }
    }

    private func title(lines: Int, font: Font) -> some View {
        Text(Self.wrapped(name, lines: lines)).scaledFont(font.weight(.semibold))
    }

    private func plate(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.horizontal, plated ? 6 : 3)
            .padding(.vertical, plated ? 4 : 2)
            .background(plated ? Color.appSystemBackground.opacity(0.85) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    static func wrapped(_ name: String, lines: Int) -> String {
        var tokens: [String] = []
        var current = ""
        var previous: Character?
        for character in name {
            let boundary = (character.isUppercase && previous?.isLowercase == true) || previous == "-" || previous == "_"
            if boundary, !current.isEmpty {
                tokens.append(current)
                current = ""
            }
            current.append(character)
            previous = character
        }
        if !current.isEmpty { tokens.append(current) }
        return balanced(tokens[...], into: min(lines, tokens.count)).joined(separator: "\n")
    }

    private static func balanced(_ tokens: ArraySlice<String>, into lines: Int) -> [String] {
        guard lines > 1, tokens.count > 1 else { return [tokens.joined()] }
        var best = [tokens.joined()]
        var score = Int.max
        for cut in (tokens.startIndex + 1)...(tokens.endIndex - lines + 1) {
            let head = tokens[tokens.startIndex..<cut].joined()
            let tail = balanced(tokens[cut...], into: lines - 1)
            let longest = max(head.count, tail.map(\.count).max() ?? 0)
            if longest < score {
                score = longest
                best = [head] + tail
            }
        }
        return best
    }
}

private struct LedgerBar: View {
    let turn: EditedTurn
    var isOpen = false
    var expanded: String?

    var body: some View {
        StatusPill(action: {}) {
            HStack(spacing: 6) {
                FileCount(files: turn.files.count).foregroundStyle(.secondary)
                DiffCounts(additions: turn.additions, deletions: turn.deletions)
                Image(systemName: "chevron.up")
                    .scaledFont(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            Color.clear
                .frame(height: 0)
                .overlay(alignment: .bottom) {
                    if isOpen {
                        LedgerPanel(turn: turn, expanded: expanded)
                            .padding(.horizontal, 12)
                            .padding(.bottom, -2)
                    }
                }
        }
    }
}

private struct LedgerPanel: View {
    let turn: EditedTurn
    let expanded: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(turn.areas) { group in
                        section(group)
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
        }
        .appGlass(in: .rect(cornerRadius: 22, style: .continuous))
        .frame(maxWidth: 420)
    }

    private var header: some View {
        HStack(spacing: 8) {
            DiffCounts(additions: turn.additions, deletions: turn.deletions)
                .scaledFont(.headline)
            FileCount(files: turn.files.count)
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text("Review")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.tint.opacity(0.14), in: .capsule)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
    }

    private func section(_ group: FileGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .scaledFont(TypeMetrics.symbol(11, weight: .semibold))
                Text(group.name)
                    .scaledFont(.footnote.weight(.semibold))
                Spacer(minLength: 4)
                DiffCounts(additions: group.additions, deletions: group.deletions)
                    .scaledFont(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
            ForEach(group.files) { file in
                row(file)
                if expanded == file.name {
                    DiffBlock(file: file)
                        .background(Color.appSystemBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
            }
        }
    }

    private func row(_ file: EditedFile) -> some View {
        return HStack(spacing: 8) {
            KindBadge(kind: file.kind)
            Text(file.name)
                .lineLimit(1)
                .scaledFont(.footnote)
            Spacer(minLength: 6)
            StatBar(file: file, largest: turn.largestFile)
            DiffCounts(additions: file.additions, deletions: file.deletions)
                .scaledFont(.caption)
                .frame(width: 58, alignment: .trailing)
            DisclosureChevron(isExpanded: expanded == file.name)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 36)
    }
}

private struct StatBar: View {
    let file: EditedFile
    let largest: Int
    private let width: CGFloat = 40

    var body: some View {
        let scale = width / CGFloat(max(largest, 1))
        HStack(spacing: 1) {
            if file.additions > 0 {
                Capsule().fill(DiffPalette.added).frame(width: max(CGFloat(file.additions) * scale, 3))
            }
            if file.deletions > 0 {
                Capsule().fill(DiffPalette.removed).frame(width: max(CGFloat(file.deletions) * scale, 3))
            }
        }
        .frame(width: width, height: 6, alignment: .leading)
        .accessibilityHidden(true)
    }
}

private struct FileStrip: View {
    let turn: EditedTurn
    var current: Int?

    var body: some View {
        ProportionalRow(spacing: 2, minimum: 4) {
            ForEach(Array(turn.files.enumerated()), id: \.element.id) { index, file in
                Capsule()
                    .fill(DiffSplit.style(additions: file.additions, deletions: file.deletions, opacity: 0.9))
                    .opacity(current.map { index <= $0 ? 1 : 0.3 } ?? 1)
                    .overlay {
                        if current == index { Capsule().strokeBorder(Color.primary, lineWidth: 1.5).padding(-2) }
                    }
                    .layoutValue(key: TreemapWeight.self, value: Double(file.lines))
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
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
            FileStrip(turn: turn)
            Text(kinds)
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color.appSystemBackground, in: shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6) }
        .background(alignment: .bottom) { edge(inset: 10, drop: 7, shape: shape) }
        .background(alignment: .bottom) { edge(inset: 20, drop: 14, shape: shape) }
        .padding(.bottom, 14)
        .padding(.top, 10)
    }

    private var kinds: String {
        let counts: [(EditedFile.Kind, String)] = [(.added, "new"), (.modified, "edited"), (.deleted, "deleted")]
        return counts.compactMap { kind, word in
            let count = turn.files.count { $0.kind == kind }
            return count > 0 ? "\(count) \(word)" : nil
        }.joined(separator: " · ")
    }

    private func edge(inset: CGFloat, drop: CGFloat, shape: RoundedRectangle) -> some View {
        shape
            .fill(Color.appSystemBackground.mix(with: .primary, by: 0.06))
            .overlay { shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.6) }
            .frame(height: 40)
            .padding(.horizontal, inset)
            .offset(y: drop)
    }
}

private struct DeckSurface: View {
    let turn: EditedTurn
    let current: Int

    var body: some View {
        VStack(spacing: 14) {
            topBar
            FileStrip(turn: turn, current: current)
                .padding(.horizontal, 24)
            GeometryReader { proxy in
                let width = proxy.size.width - 48
                HStack(alignment: .top, spacing: 12) {
                    card(current - 1).frame(width: width).scaleEffect(0.94, anchor: .trailing).opacity(0.7)
                    card(current).frame(width: width)
                    card(current + 1).frame(width: width).scaleEffect(0.94, anchor: .leading).opacity(0.7)
                }
                .offset(x: 24 - (width + 12))
            }
            bottomBar
        }
        .padding(.top, 8)
        .background { Color.appSecondarySystemBackground.ignoresSafeArea() }
    }

    private var topBar: some View {
        HStack {
            GlassCircleButton(systemImage: "xmark", feedback: nil) {}
            Spacer()
            VStack(spacing: 2) {
                Text("\(current + 1) of \(turn.files.count)")
                    .scaledFont(.subheadline.weight(.semibold))
                DiffCounts(additions: turn.additions, deletions: turn.deletions)
                    .scaledFont(.caption.weight(.medium))
            }
            Spacer()
            GlassCircleButton(systemImage: "square.grid.2x2", feedback: nil) {}
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder private func card(_ index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if turn.files.indices.contains(index) {
            let file = turn.files[index]
            VStack(alignment: .leading, spacing: 0) {
                FileTitle(file: file)
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 10)
                Divider()
                ScrollView {
                    DiffBlock(file: file)
                        .padding(.vertical, 6)
                }
                .scrollIndicators(.hidden)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.appSystemBackground)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6) }
            .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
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
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }
}

private struct DeckPreview: View {
    let turn: EditedTurn
    let current: Int
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    var body: some View {
        DeckSurface(turn: turn, current: current)
            .tint(theme.theme.colors.accentTint)
            .environment(theme)
    }
}

private extension ChatScreenPreviewPills {
    static func ledger(_ turn: EditedTurn, open: Bool = false, expanded: String? = nil) -> ChatScreenPreviewPills {
        ChatScreenPreviewPills(bar: { AnyView(LedgerBar(turn: turn, isOpen: open, expanded: expanded)) })
    }
}

#Preview("1 · Large turn at rest") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) { ChangeMap(turn: .large) }
    }
}

#Preview("1 · Large turn, folder and file opened") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            ChangeMap(turn: .large, area: "Core", opened: "GatewayMethods.swift")
        }
    }
}

#Preview("1 · Small turn, file opened") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) { ChangeMap(turn: .small, opened: "ComposerMetrics.swift") }
    }
}

#Preview("2 · Large turn at rest") {
    ChatScreenPreview(pills: .ledger(.large)) {
        TurnEditsScenarioView(TurnEditsScenario.large) { EmptyView() }
    }
}

#Preview("2 · Large turn, panel open") {
    ChatScreenPreview(pills: .ledger(.large, open: true)) {
        TurnEditsScenarioView(TurnEditsScenario.large) { EmptyView() }
    }
}

#Preview("2 · Small turn, file expanded") {
    ChatScreenPreview(pills: .ledger(.small, open: true, expanded: "ComposerMetrics.swift")) {
        TurnEditsScenarioView(TurnEditsScenario.small) { EmptyView() }
    }
}

#Preview("3 · Large turn at rest") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) { DeckToken(turn: .large) }
    }
}

#Preview("3 · Large turn, deck open") {
    DeckPreview(turn: .large, current: 1)
}

#Preview("3 · Small turn at rest") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) { DeckToken(turn: .small) }
    }
}
#endif
