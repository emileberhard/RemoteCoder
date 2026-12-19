#if DEBUG
import SwiftUI

private enum FootprintFileKind {
    case added, modified, deleted

    init(_ kind: CodexAppServerV2.PatchChangeKind) {
        switch kind {
        case .add: self = .added
        case .delete: self = .deleted
        case .update: self = .modified
        }
    }

    var letter: String {
        switch self {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        }
    }

    var foreground: Color {
        switch self {
        case .added: DiffPalette.added
        case .modified: .secondary
        case .deleted: DiffPalette.removed
        }
    }

    var background: Color {
        switch self {
        case .added: DiffPalette.added.opacity(0.14)
        case .modified: .appSubtleFill
        case .deleted: DiffPalette.removed.opacity(0.14)
        }
    }
}

private struct FootprintArea: Identifiable, Hashable {
    let id: String
    let name: String
    let color: Color
}

private struct FootprintFile: Identifiable {
    let relativePath: String
    let areaID: String
    let kind: FootprintFileKind
    let additions: Int
    let deletions: Int
    let change: CodexAppServerV2.FileUpdateChange

    var id: String { relativePath }
    var name: String { (relativePath as NSString).lastPathComponent }
    var directory: String { (relativePath as NSString).deletingLastPathComponent }
    var subfolder: String {
        let dir = directory
        if dir == areaID { return "" }
        if dir.hasPrefix(areaID + "/") {
            return String(dir.dropFirst(areaID.count + 1))
        }
        return dir
    }

    var diffRows: [DiffRow] {
        let diff = change.diff ?? ""
        let patch: String
        switch change.kind {
        case .add:
            var lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.last?.isEmpty == true { lines.removeLast() }
            let body = lines.map { "+" + $0 }.joined(separator: "\n")
            patch = "diff --git a/\(relativePath) b/\(relativePath)\nnew file mode 100644\n--- /dev/null\n+++ b/\(relativePath)\n@@ -0,0 +1,\(lines.count) @@\n\(body)\n"
        case .delete:
            var lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.last?.isEmpty == true { lines.removeLast() }
            let body = lines.map { "-" + $0 }.joined(separator: "\n")
            patch = "diff --git a/\(relativePath) b/\(relativePath)\ndeleted file mode 100644\n--- a/\(relativePath)\n+++ /dev/null\n@@ -1,\(lines.count) +0,0 @@\n\(body)\n"
        case .update:
            patch = "diff --git a/\(relativePath) b/\(relativePath)\n--- a/\(relativePath)\n+++ b/\(relativePath)\n\(diff)\n"
        }
        let file = ChangeSnapshot.File(patch: patch, additions: additions, deletions: deletions, omitted: nil, replacedInvalidUtf8: false)
        let snapshot = ChangeSnapshot(
            source: .uncommitted,
            root: PreviewFixtures.workingDirectory,
            branch: nil,
            base: nil,
            capturedAtMs: 0,
            files: [file],
            unlistedFiles: 0,
            complete: true
        )
        return ChangeReviewPreparation.review(of: snapshot, revision: 1).files.first?.rows ?? []
    }
}

private struct FootprintTurn {
    struct AreaBucket: Identifiable {
        let area: FootprintArea
        let files: [FootprintFile]

        var id: String { area.id }
        var additions: Int { files.reduce(0) { $0 + $1.additions } }
        var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    }

    let files: [FootprintFile]
    let areaBuckets: [AreaBucket]
    let additions: Int
    let deletions: Int

    init(_ turn: TurnEditsScenarioTurn) {
        let ramp: [Color] = [
            Color(red: 0.22, green: 0.30, blue: 0.62),
            Color(red: 0.19, green: 0.49, blue: 0.87),
            Color(red: 0.24, green: 0.66, blue: 0.84),
            Color(red: 0.51, green: 0.58, blue: 0.78),
            Color(red: 0.64, green: 0.67, blue: 0.72),
        ]
        let rootPrefix = PreviewFixtures.workingDirectory + "/"
        var grouped: [String: [FootprintFile]] = [:]
        var firstSeen: [String: Int] = [:]
        var derived: [FootprintFile] = []

        for (index, change) in turn.changes.enumerated() {
            let rel = change.path.hasPrefix(rootPrefix) ? String(change.path.dropFirst(rootPrefix.count)) : change.path
            let top = rel.split(separator: "/").first.map(String.init) ?? rel
            if firstSeen[top] == nil { firstSeen[top] = index }
            let counts = EditPreview(change).counts
            let file = FootprintFile(
                relativePath: rel,
                areaID: top,
                kind: FootprintFileKind(change.kind),
                additions: counts?.additions ?? 0,
                deletions: counts?.deletions ?? 0,
                change: change
            )
            derived.append(file)
            grouped[top, default: []].append(file)
        }

        let sortedIDs = grouped.keys.sorted { lhs, rhs in
            let lc = grouped[lhs]?.count ?? 0
            let rc = grouped[rhs]?.count ?? 0
            if lc != rc { return lc > rc }
            return (firstSeen[lhs] ?? 0) < (firstSeen[rhs] ?? 0)
        }

        self.files = derived
        self.areaBuckets = sortedIDs.enumerated().map { rank, id in
            let color = ramp[min(rank, ramp.count - 1)]
            return AreaBucket(
                area: FootprintArea(id: id, name: id, color: color),
                files: grouped[id] ?? []
            )
        }
        let totals = turn.edits.totals.lines
        self.additions = totals?.additions ?? derived.reduce(0) { $0 + $1.additions }
        self.deletions = totals?.deletions ?? derived.reduce(0) { $0 + $1.deletions }
    }

    func bucket(for areaID: String) -> AreaBucket? {
        areaBuckets.first { $0.id == areaID }
    }
}

private struct FootprintFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width + horizontalSpacing
            usedWidth = max(usedWidth, x - horizontalSpacing)
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: min(usedWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct FootprintKindBadge: View {
    let kind: FootprintFileKind

    var body: some View {
        Text(kind.letter)
            .scaledFont(.caption2.weight(.bold).monospaced())
            .foregroundStyle(kind.foreground)
            .scaledFrame(width: 18, height: 18)
            .background(kind.background, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct FileDiffNumbers: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: 4) {
            if additions > 0 || deletions == 0 {
                Text("+\(additions)").foregroundStyle(DiffPalette.added)
            }
            if deletions > 0 {
                Text("−\(deletions)").foregroundStyle(DiffPalette.removed)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(additions) added, \(deletions) removed")
    }
}

private struct ChangeFootprintCard: View {
    let turn: FootprintTurn
    var selectedAreaID: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if turn.files.count <= 3 {
                Divider().padding(.leading, 14)
                smallFileList
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    segmentedBar
                    areaChips
                }
                .padding(.horizontal, 14)
                .padding(.bottom, selectedBucket == nil ? 12 : 10)
                if let bucket = selectedBucket {
                    expandedAreaPanel(bucket)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                    reviewAllFooter
                }
            }
        }
        .appContentSurface(.standard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var selectedBucket: FootprintTurn.AreaBucket? {
        guard let selectedAreaID else { return nil }
        return turn.bucket(for: selectedAreaID)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(turn.files.count == 1 ? "1 file" : "\(turn.files.count) files")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            DiffCounts(additions: turn.additions, deletions: turn.deletions)
                .scaledFont(.subheadline.weight(.semibold))
            Image(systemName: "chevron.right")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var segmentedBar: some View {
        let buckets = turn.areaBuckets
        let totalFiles = max(turn.files.count, 1)
        return GeometryReader { proxy in
            let gap: CGFloat = 2
            let gapsTotal = gap * CGFloat(max(buckets.count - 1, 0))
            let usable = max(proxy.size.width - gapsTotal, 0)
            HStack(spacing: gap) {
                ForEach(buckets) { bucket in
                    let width = max(8, usable * CGFloat(bucket.files.count) / CGFloat(totalFiles))
                    let isDimmed = selectedAreaID != nil && selectedAreaID != bucket.id
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(bucket.area.color.opacity(isDimmed ? 0.22 : 1))
                        .frame(width: width)
                }
            }
        }
        .frame(height: 7)
        .clipShape(.capsule)
    }

    private var areaChips: some View {
        FootprintFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(turn.areaBuckets) { bucket in
                let isSelected = selectedAreaID == bucket.id
                HStack(spacing: 5) {
                    Circle()
                        .fill(isSelected ? Color.white.opacity(0.92) : bucket.area.color)
                        .frame(width: 6, height: 6)
                    Text(bucket.area.name)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .lineLimit(1)
                    Text("\(bucket.files.count)")
                        .scaledFont(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(isSelected ? bucket.area.color : Color.appSubtleFill)
                )
            }
        }
    }

    private var smallFileList: some View {
        VStack(spacing: 0) {
            ForEach(Array(turn.files.enumerated()), id: \.element.id) { index, file in
                if index > 0 { Divider().padding(.leading, 42) }
                fileRow(file, subtitle: file.directory)
            }
        }
    }

    private func expandedAreaPanel(_ bucket: FootprintTurn.AreaBucket) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(bucket.area.color)
                    .frame(width: 3, height: 14)
                Text(bucket.area.name)
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(bucket.files.count == 1 ? "1 file" : "\(bucket.files.count) files")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                DiffCounts(additions: bucket.additions, deletions: bucket.deletions)
                    .scaledFont(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(bucket.area.color.opacity(0.08))

            Divider()

            ForEach(Array(bucket.files.enumerated()), id: \.element.id) { index, file in
                if index > 0 { Divider().padding(.leading, 40) }
                fileRow(file, subtitle: file.subfolder)
            }
        }
        .background(Color.appSystemBackground)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(bucket.area.color.opacity(0.32), lineWidth: 1)
        }
    }

    private func fileRow(_ file: FootprintFile, subtitle: String) -> some View {
        HStack(spacing: 10) {
            FootprintKindBadge(kind: file.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 6)
            FileDiffNumbers(additions: file.additions, deletions: file.deletions)
                .scaledFont(.caption.weight(.medium))
            Image(systemName: "chevron.right")
                .scaledFont(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var reviewAllFooter: some View {
        HStack(spacing: 4) {
            Spacer()
            Text("Review all \(turn.files.count) files")
            Image(systemName: "chevron.right")
                .scaledFont(.caption2.weight(.semibold))
        }
        .scaledFont(.caption.weight(.semibold))
        .foregroundStyle(.tint)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct FootprintFileDiffSheet: View {
    let scenario: TurnEditsScenarioTurn
    let turn: FootprintTurn
    let areaID: String
    let fileRelativePath: String
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    init(_ scenario: TurnEditsScenarioTurn, areaID: String, fileRelativePath: String) {
        self.scenario = scenario
        self.turn = FootprintTurn(scenario)
        self.areaID = areaID
        self.fileRelativePath = fileRelativePath
    }

    var body: some View {
        let bucket = turn.bucket(for: areaID) ?? turn.areaBuckets[0]
        let fileIndex = bucket.files.firstIndex(where: { $0.relativePath == fileRelativePath }) ?? 0
        let file = bucket.files[fileIndex]
        let rows = file.diffRows
        let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count

        ZStack(alignment: .bottom) {
            ChatScreenPreview(pills: .none) {
                TurnEditsScenarioView(scenario) {
                    ChangeFootprintCard(turn: turn, selectedAreaID: bucket.id)
                }
                Color.clear.frame(height: 120)
            }
            .overlay {
                Color.black.opacity(0.18).ignoresSafeArea()
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Spacer()
                    Capsule()
                        .fill(Color.primary.opacity(0.24))
                        .frame(width: 36, height: 5)
                    Spacer()
                }
                .padding(.top, 8)
                .padding(.bottom, 8)

                HStack(spacing: 10) {
                    Image(systemName: "xmark")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .appGlass(in: .circle)

                    FootprintKindBadge(kind: file.kind)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.name)
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(file.directory)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }

                    Spacer(minLength: 6)

                    DiffCounts(additions: file.additions, deletions: file.deletions)
                        .scaledFont(.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

                HStack(spacing: 6) {
                    Circle()
                        .fill(bucket.area.color)
                        .frame(width: 7, height: 7)
                    Text(bucket.area.name)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("· \(fileIndex + 1) of \(bucket.files.count)")
                        .scaledFont(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        Text("All \(turn.files.count)")
                            .foregroundStyle(.secondary)
                        DiffCounts(additions: turn.additions, deletions: turn.deletions)
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .scaledFont(.caption.weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(bucket.area.color.opacity(0.08))

                Divider()

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        switch row.kind {
                        case .gap(let hidden, let section):
                            HStack(spacing: 8) {
                                Image(systemName: "ellipsis")
                                    .scaledFont(TypeMetrics.symbol(11, weight: .semibold))
                                if let hidden {
                                    Text("\(hidden) lines")
                                }
                                if !section.isEmpty {
                                    Text(section)
                                        .fontDesign(.monospaced)
                                        .lineLimit(1)
                                }
                            }
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(.secondary.opacity(0.06))
                        case .line(let kind):
                            DiffLineView(row: row, kind: kind, gutterDigits: digits)
                        }
                    }
                }
                .padding(.bottom, 12)

                Divider()

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(fileIndex > 0 ? Color.primary : Color.secondary.opacity(0.35))
                            .frame(width: 34, height: 34)
                            .background(Color.appSubtleFill, in: .circle)
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(fileIndex + 1 < bucket.files.count ? Color.primary : Color.secondary.opacity(0.35))
                            .frame(width: 34, height: 34)
                            .background(Color.appSubtleFill, in: .circle)
                    }

                    Text("Next file")
                        .scaledFont(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        Image(systemName: "text.bubble")
                            .scaledFont(.caption.weight(.semibold))
                        Text("Comment")
                            .scaledFont(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(theme.theme.colors.accentTint, in: .capsule)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity)
            .background(
                UnevenRoundedRectangle(
                    topLeadingRadius: 32,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 32,
                    style: .continuous
                )
                .fill(Color.appSystemBackground)
                .shadow(color: .black.opacity(0.22), radius: 22, y: -4)
                .ignoresSafeArea(edges: .bottom)
            )
            .overlay(alignment: .top) {
                UnevenRoundedRectangle(
                    topLeadingRadius: 32,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 32,
                    style: .continuous
                )
                .strokeBorder(Color.appHairline, lineWidth: 0.6)
                .ignoresSafeArea(edges: .bottom)
            }
            .environment(theme)
            .tint(theme.theme.colors.accentTint)
        }
    }
}

#Preview("1 · Large turn at rest") {
    let turn = FootprintTurn(TurnEditsScenario.large)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            ChangeFootprintCard(turn: turn)
        }
    }
}

#Preview("2 · Small turn at rest") {
    let turn = FootprintTurn(TurnEditsScenario.small)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) {
            ChangeFootprintCard(turn: turn)
        }
    }
}

#Preview("3 · Large turn · overview") {
    let turn = FootprintTurn(TurnEditsScenario.large)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            ChangeFootprintCard(turn: turn, selectedAreaID: "RemoteCoder")
        }
    }
}

#Preview("4 · Large turn · file diff") {
    FootprintFileDiffSheet(
        TurnEditsScenario.large,
        areaID: "RemoteCoder",
        fileRelativePath: "RemoteCoder/UI/Chat/Composer/ChatComposerView.swift"
    )
}
#endif
