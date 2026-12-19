#if DEBUG
import SwiftUI

private enum TurnFileKind {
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

    var color: Color {
        switch self {
        case .added: .green
        case .modified: .blue
        case .deleted: .red
        }
    }
}

private struct TurnArea: Identifiable, Hashable {
    let id: String
    let name: String
    let color: Color
}

private struct DerivedFile: Identifiable {
    let index: Int
    let relativePath: String
    let area: TurnArea
    let kind: TurnFileKind
    let additions: Int
    let deletions: Int
    let change: CodexAppServerV2.FileUpdateChange

    var id: String { relativePath }
    var name: String { (relativePath as NSString).lastPathComponent }
    var directory: String { (relativePath as NSString).deletingLastPathComponent }
    var subfolder: String {
        let dir = directory
        if dir == area.id { return "" }
        if dir.hasPrefix(area.id + "/") {
            return String(dir.dropFirst(area.id.count + 1))
        }
        return dir
    }
    var churn: Int { additions + deletions }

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

private struct DerivedTurn {
    let files: [DerivedFile]
    let additions: Int
    let deletions: Int

    var totalLines: Int { additions + deletions }

    init(_ turn: TurnEditsScenarioTurn) {
        let palette: [Color] = [.blue, .orange, .purple, .teal, .pink, .indigo]
        let rootPrefix = PreviewFixtures.workingDirectory + "/"
        var areaOrder: [String] = []
        var areaColors: [String: Color] = [:]

        var derived: [DerivedFile] = []
        for (index, change) in turn.changes.enumerated() {
            let rel = change.path.hasPrefix(rootPrefix) ? String(change.path.dropFirst(rootPrefix.count)) : change.path
            let top = rel.split(separator: "/").first.map(String.init) ?? rel
            if areaColors[top] == nil {
                areaColors[top] = palette[areaOrder.count % palette.count]
                areaOrder.append(top)
            }
            let counts = EditPreview(change).counts
            derived.append(DerivedFile(
                index: index,
                relativePath: rel,
                area: TurnArea(id: top, name: top, color: areaColors[top] ?? .blue),
                kind: TurnFileKind(change.kind),
                additions: counts?.additions ?? 0,
                deletions: counts?.deletions ?? 0,
                change: change
            ))
        }
        self.files = derived
        let totals = turn.edits.totals.lines
        self.additions = totals?.additions ?? derived.reduce(0) { $0 + $1.additions }
        self.deletions = totals?.deletions ?? derived.reduce(0) { $0 + $1.deletions }
    }

    struct AreaBucket: Identifiable {
        let area: TurnArea
        let files: [DerivedFile]

        var id: String { area.id }
        var additions: Int { files.reduce(0) { $0 + $1.additions } }
        var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
        var churn: Int { additions + deletions }
    }

    var areaBuckets: [AreaBucket] {
        var order: [TurnArea] = []
        var map: [String: [DerivedFile]] = [:]
        for file in files {
            if map[file.area.id] == nil { order.append(file.area) }
            map[file.area.id, default: []].append(file)
        }
        return order.map { AreaBucket(area: $0, files: map[$0.id] ?? []) }
            .sorted { $0.churn > $1.churn }
    }

    struct FolderGroup: Identifiable {
        let directory: String
        let files: [DerivedFile]

        var id: String { directory }
        var additions: Int { files.reduce(0) { $0 + $1.additions } }
        var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    }

    var folderGroups: [FolderGroup] {
        var order: [String] = []
        var map: [String: [DerivedFile]] = [:]
        for file in files {
            if map[file.directory] == nil { order.append(file.directory) }
            map[file.directory, default: []].append(file)
        }
        return order.map { FolderGroup(directory: $0, files: map[$0] ?? []) }
    }
}

private struct FileKindBadge: View {
    let kind: TurnFileKind

    var body: some View {
        Text(kind.letter)
            .scaledFont(.caption2.weight(.bold).monospaced())
            .foregroundStyle(kind.color)
            .scaledFrame(width: 18, height: 18)
            .background(kind.color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct FileRatioBar: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        let total = max(additions + deletions, 1)
        let addRatio = CGFloat(additions) / CGFloat(total)
        let hasBoth = additions > 0 && deletions > 0
        GeometryReader { proxy in
            let gap: CGFloat = hasBoth ? 1.5 : 0
            let available = max(proxy.size.width - gap, 0)
            let addWidth = additions == 0 ? 0 : max(3, available * addRatio)
            let delWidth = deletions == 0 ? 0 : max(3, available - addWidth)
            HStack(spacing: gap) {
                if additions > 0 {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(DiffPalette.added)
                        .frame(width: addWidth)
                }
                if deletions > 0 {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(DiffPalette.removed)
                        .frame(width: delWidth)
                }
            }
        }
        .frame(width: 34, height: 5)
        .accessibilityHidden(true)
    }
}

private struct FootprintCard: View {
    let turn: DerivedTurn
    var selectedAreaID: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if turn.files.count <= 3 {
                Divider().padding(.leading, 14)
                smallFileList
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    stackedBar
                    areaLegend
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                if let bucket = selectedBucket {
                    Divider()
                    expandedAreaFiles(bucket)
                    Divider()
                    expandedFooter(bucket)
                }
            }
        }
        .appContentSurface(.standard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.top, 10)
    }

    private var selectedBucket: DerivedTurn.AreaBucket? {
        guard let selectedAreaID else { return nil }
        return turn.areaBuckets.first { $0.id == selectedAreaID }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(turn.files.count == 1 ? "1 file" : "\(turn.files.count) files")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            if turn.files.count > 3 {
                Text("· \(turn.areaBuckets.count) areas")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            DiffCounts(additions: turn.additions, deletions: turn.deletions)
                .scaledFont(.subheadline.weight(.semibold))
            Image(systemName: "chevron.right")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var stackedBar: some View {
        let buckets = turn.areaBuckets
        let totalChurn = max(turn.totalLines, 1)
        return GeometryReader { proxy in
            let gap: CGFloat = 2
            let gapsTotal = gap * CGFloat(max(buckets.count - 1, 0))
            let usable = max(proxy.size.width - gapsTotal, 0)
            HStack(spacing: gap) {
                ForEach(buckets) { bucket in
                    let width = max(6, usable * CGFloat(bucket.churn) / CGFloat(totalChurn))
                    let isDimmed = selectedAreaID != nil && selectedAreaID != bucket.id
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(bucket.area.color.opacity(isDimmed ? 0.22 : 1))
                        .frame(width: width)
                }
            }
        }
        .frame(height: 8)
        .clipShape(.capsule)
    }

    private var areaLegend: some View {
        let buckets = turn.areaBuckets
        let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(buckets) { bucket in
                let isSelected = selectedAreaID == bucket.id
                HStack(spacing: 6) {
                    Circle()
                        .fill(bucket.area.color)
                        .frame(width: 7, height: 7)
                    Text(bucket.area.name)
                        .scaledFont(.caption.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text("\(bucket.files.count)")
                        .scaledFont(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(isSelected ? .primary : .tertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? Color.appSelectedFill : Color.appSubtleFill)
                )
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(bucket.area.color.opacity(0.65), lineWidth: 1)
                    }
                }
            }
        }
    }

    private var smallFileList: some View {
        VStack(spacing: 0) {
            ForEach(Array(turn.files.enumerated()), id: \.element.id) { index, file in
                if index > 0 { Divider().padding(.leading, 42) }
                HStack(spacing: 10) {
                    FileKindBadge(kind: file.kind)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.name)
                            .scaledFont(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if !file.subfolder.isEmpty {
                            Text(file.subfolder)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    Spacer(minLength: 6)
                    FileRatioBar(additions: file.additions, deletions: file.deletions)
                    DiffCounts(additions: file.additions, deletions: file.deletions)
                        .scaledFont(.caption.weight(.medium))
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func expandedAreaFiles(_ bucket: DerivedTurn.AreaBucket) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(bucket.files.enumerated()), id: \.element.id) { index, file in
                if index > 0 { Divider().padding(.leading, 42) }
                HStack(spacing: 10) {
                    FileKindBadge(kind: file.kind)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.name)
                            .scaledFont(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if !file.subfolder.isEmpty {
                            Text(file.subfolder)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    Spacer(minLength: 6)
                    DiffCounts(additions: file.additions, deletions: file.deletions)
                        .scaledFont(.caption.weight(.medium))
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
    }

    private func expandedFooter(_ bucket: DerivedTurn.AreaBucket) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(bucket.area.color)
                .frame(width: 6, height: 6)
            Text(bucket.area.name)
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            DiffCounts(additions: bucket.additions, deletions: bucket.deletions)
                .scaledFont(.caption.weight(.medium))
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Text("Review all \(turn.files.count)")
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.semibold))
            }
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(.tint)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private enum GlassDockMode {
    case closed
    case list
    case diffPeek(fileIndex: Int)
}

private struct ComposerGlassDock: View {
    let turn: DerivedTurn
    let mode: GlassDockMode

    private var isClosed: Bool {
        if case .closed = mode { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 8) {
            StatusPill(action: {}) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(isClosed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    Text(turn.files.count == 1 ? "1 file" : "\(turn.files.count) files")
                        .foregroundStyle(.primary)
                    DiffCounts(additions: turn.additions, deletions: turn.deletions)
                    Image(systemName: isClosed ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            if !isClosed {
                Color.clear
                    .frame(height: 0)
                    .overlay(alignment: .bottom) {
                        trayContent
                            .frame(maxWidth: 400)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 2)
                    }
            }
        }
    }

    @ViewBuilder private var trayContent: some View {
        switch mode {
        case .closed:
            EmptyView()
        case .list:
            GlassFileListTray(turn: turn)
        case .diffPeek(let fileIndex):
            if turn.files.indices.contains(fileIndex) {
                GlassDiffPeekTray(turn: turn, file: turn.files[fileIndex])
            }
        }
    }
}

private struct GlassFileListTray: View {
    let turn: DerivedTurn
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let added = turn.files.filter { $0.kind == .added }.count
        let modified = turn.files.filter { $0.kind == .modified }.count
        let deleted = turn.files.filter { $0.kind == .deleted }.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Last Turn")
                            .scaledFont(.subheadline.weight(.semibold))
                        Text("· \(turn.files.count) files")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    DiffCounts(additions: turn.additions, deletions: turn.deletions)
                        .scaledFont(.caption.weight(.semibold))
                }
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Text("Full Review")
                        .scaledFont(.caption.weight(.semibold))
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .scaledFont(.caption2.weight(.semibold))
                }
                .foregroundStyle(.tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.tint.opacity(0.14), in: .capsule)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            HStack(spacing: 6) {
                filterChip("All \(turn.files.count)", selected: true)
                if added > 0 { filterChip("Added \(added)", selected: false) }
                if modified > 0 { filterChip("Modified \(modified)", selected: false) }
                if deleted > 0 { filterChip("Deleted \(deleted)", selected: false) }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider()

            VStack(spacing: 0) {
                ForEach(Array(turn.files.prefix(6).enumerated()), id: \.element.id) { index, file in
                    if index > 0 { Divider().padding(.leading, 42) }
                    HStack(spacing: 10) {
                        FileKindBadge(kind: file.kind)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.name)
                                .scaledFont(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(file.directory)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        Spacer(minLength: 6)
                        DiffCounts(additions: file.additions, deletions: file.deletions)
                            .scaledFont(.caption.weight(.medium))
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, (colorScheme == .dark ? Color.black : Color.white).opacity(0.32)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 20)
                .allowsHitTesting(false)
            }
        }
        .clipShape(.rect(cornerRadius: 22, style: .continuous))
        .appGlass(in: .rect(cornerRadius: 22, style: .continuous))
    }

    private func filterChip(_ title: String, selected: Bool) -> some View {
        Text(title)
            .scaledFont(.caption.weight(selected ? .semibold : .medium))
            .foregroundStyle(selected ? .primary : .secondary)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(selected ? Color.appSelectedFill : Color.appSubtleFill, in: .capsule)
    }
}

private struct GlassDiffPeekTray: View {
    let turn: DerivedTurn
    let file: DerivedFile

    var body: some View {
        let rows = Array(file.diffRows.prefix(12))
        let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .scaledFont(.caption.weight(.bold))
                    Text("\(turn.files.count) files")
                        .scaledFont(.footnote.weight(.semibold))
                }
                .foregroundStyle(.tint)
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(file.name)
                        .scaledFont(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    DiffCounts(additions: file.additions, deletions: file.deletions)
                        .scaledFont(.caption2.weight(.semibold))
                }
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    switch row.kind {
                    case .gap(let hidden, let section):
                        HStack(spacing: 6) {
                            Image(systemName: "ellipsis")
                                .scaledFont(TypeMetrics.symbol(10, weight: .semibold))
                            if let hidden {
                                Text("\(hidden) unchanged lines")
                            }
                            if !section.isEmpty {
                                Text(section)
                                    .fontDesign(.monospaced)
                                    .lineLimit(1)
                            }
                        }
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.secondary.opacity(0.08))
                    case .line(let kind):
                        DiffLineView(row: row, kind: kind, gutterDigits: digits)
                            .lineLimit(2)
                    }
                }
            }
            .padding(.vertical, 4)
            .background(Color.appSystemBackground.opacity(0.94))

            Divider()

            HStack {
                Text(file.directory)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 8)
                Text("Next file ›")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .clipShape(.rect(cornerRadius: 22, style: .continuous))
        .appGlass(in: .rect(cornerRadius: 22, style: .continuous))
    }
}

private struct TurnStamp: View {
    let turn: DerivedTurn

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "square.stack")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(turn.files.count == 1 ? "1 file" : "\(turn.files.count) files")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
            DiffCounts(additions: turn.additions, deletions: turn.deletions)
                .scaledFont(.footnote.weight(.semibold))
            Image(systemName: "chevron.right")
                .scaledFont(.caption2.weight(.bold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .appContentSurface(.standard, in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.appHairline, lineWidth: 0.6)
        }
        .padding(.top, 8)
    }
}

private struct ReviewedProgressPill: View {
    let reviewed: Int
    let total: Int

    var body: some View {
        let fraction = total > 0 ? CGFloat(reviewed) / CGFloat(total) : 0
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.14), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(DiffPalette.added, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            Text("\(reviewed)/\(total)")
                .scaledFont(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.appSubtleFill, in: .capsule)
    }
}

private struct MediumReviewSheetView: View {
    let scenario: TurnEditsScenarioTurn
    let turn: DerivedTurn
    let reviewedCount: Int
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    init(_ scenario: TurnEditsScenarioTurn, reviewedCount: Int = 3) {
        self.scenario = scenario
        self.turn = DerivedTurn(scenario)
        self.reviewedCount = reviewedCount
    }

    var body: some View {
        let groups = turn.folderGroups
        ZStack(alignment: .bottom) {
            ChatScreenPreview(pills: .none) {
                TurnEditsScenarioView(scenario) {
                    TurnStamp(turn: turn)
                }
                Color.clear.frame(height: 375)
            }
            .overlay {
                Color.black.opacity(0.18).ignoresSafeArea()
            }

            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.primary.opacity(0.24))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                HStack(spacing: 10) {
                    Image(systemName: "xmark")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .appGlass(in: .circle)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("Turn Changes")
                            .scaledFont(.headline)
                        HStack(spacing: 6) {
                            Text("\(turn.files.count) files")
                                .foregroundStyle(.secondary)
                            DiffCounts(additions: turn.additions, deletions: turn.deletions)
                        }
                        .scaledFont(.caption.weight(.semibold))
                    }

                    Spacer(minLength: 6)

                    ReviewedProgressPill(reviewed: reviewedCount, total: turn.files.count)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)

                Divider()

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(groups.prefix(3).enumerated()), id: \.element.id) { groupIndex, group in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(group.directory)
                                    .scaledFont(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 8)
                                DiffCounts(additions: group.additions, deletions: group.deletions)
                                    .scaledFont(.caption2.weight(.semibold))
                            }
                            .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                let limit = groupIndex == 2 ? 1 : group.files.count
                                ForEach(Array(group.files.prefix(limit).enumerated()), id: \.element.id) { index, file in
                                    let isReviewed = file.index < reviewedCount
                                    if index > 0 { Divider().padding(.leading, 44) }
                                    HStack(spacing: 10) {
                                        Image(systemName: isReviewed ? "checkmark.circle.fill" : "circle")
                                            .scaledFont(.subheadline)
                                            .foregroundStyle(isReviewed ? DiffPalette.added : Color.secondary.opacity(0.45))
                                        FileKindBadge(kind: file.kind)
                                        Text(file.name)
                                            .scaledFont(.subheadline.weight(.medium))
                                            .foregroundStyle(isReviewed ? .secondary : .primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 6)
                                        DiffCounts(additions: file.additions, deletions: file.deletions)
                                            .scaledFont(.caption.weight(.medium))
                                        Image(systemName: "chevron.right")
                                            .scaledFont(.caption2.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                }
                            }
                            .themedSurface(cornerRadius: 14, fill: .elevated, stroke: .standard)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 34, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 34, style: .continuous)
                    .fill(Color.appSystemBackground)
                    .shadow(color: .black.opacity(0.22), radius: 22, y: -4)
                    .ignoresSafeArea(edges: .bottom)
            )
            .overlay(alignment: .top) {
                UnevenRoundedRectangle(topLeadingRadius: 34, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 34, style: .continuous)
                    .strokeBorder(Color.appHairline, lineWidth: 0.6)
                    .ignoresSafeArea(edges: .bottom)
            }
            .environment(theme)
            .tint(theme.theme.colors.accentTint)
        }
    }
}

private struct LargeDiffSheetView: View {
    let scenario: TurnEditsScenarioTurn
    let turn: DerivedTurn
    let startIndex: Int
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    init(_ scenario: TurnEditsScenarioTurn, startIndex: Int) {
        self.scenario = scenario
        self.turn = DerivedTurn(scenario)
        self.startIndex = startIndex
    }

    var body: some View {
        let shownFiles = Array(turn.files.dropFirst(startIndex).prefix(3))
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            ChatScreenPreview(pills: .none) {
                TurnEditsScenarioView(scenario) {
                    TurnStamp(turn: turn)
                }
            }
            .clipShape(.rect(cornerRadius: 24, style: .continuous))
            .scaleEffect(0.92, anchor: .top)
            .opacity(0.55)

            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.primary.opacity(0.24))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .scaledFont(.caption.weight(.bold))
                        Text("Files")
                            .scaledFont(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .appGlass(in: .capsule)

                    Spacer(minLength: 4)

                    VStack(spacing: 1) {
                        Text("\(startIndex + 1) of \(turn.files.count)")
                            .scaledFont(.footnote.weight(.semibold).monospacedDigit())
                        DiffCounts(additions: turn.additions, deletions: turn.deletions)
                            .scaledFont(.caption2.weight(.semibold))
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "xmark")
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(width: 32, height: 32)
                        .appGlass(in: .circle)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(shownFiles.enumerated()), id: \.element.id) { offset, file in
                            let rows = file.diffRows
                            let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
                            HStack(spacing: 8) {
                                FileKindBadge(kind: file.kind)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.name)
                                        .scaledFont(.subheadline.weight(.semibold))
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
                                    .scaledFont(.caption.weight(.semibold))
                                HStack(spacing: 4) {
                                    Image(systemName: offset == 0 ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(offset == 0 ? DiffPalette.added : Color.secondary.opacity(0.45))
                                    Text("Viewed")
                                        .foregroundStyle(offset == 0 ? .primary : .secondary)
                                }
                                .scaledFont(.caption.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    (offset == 0 ? DiffPalette.added.opacity(0.14) : Color.appSubtleFill),
                                    in: .capsule
                                )
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.appSecondarySystemBackground)

                            Divider()

                            ForEach(rows) { row in
                                switch row.kind {
                                case .gap(let hidden, let section):
                                    HStack(spacing: 8) {
                                        Image(systemName: "ellipsis")
                                            .scaledFont(TypeMetrics.symbol(11, weight: .semibold))
                                        if let hidden {
                                            Text("\(hidden) unchanged lines")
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
                                    .padding(.vertical, 5)
                                    .background(.secondary.opacity(0.06))
                                case .line(let kind):
                                    DiffLineView(row: row, kind: kind, gutterDigits: digits)
                                }
                            }

                            Divider()
                        }
                    }
                }
                .scrollIndicators(.hidden)

                Divider()

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .scaledFont(.caption.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .background(Color.appSubtleFill, in: .circle)
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .background(Color.appSubtleFill, in: .circle)
                    }
                    .foregroundStyle(.secondary)

                    Spacer()

                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                            .scaledFont(.caption.weight(.bold))
                        Text("Next Unreviewed")
                            .scaledFont(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(theme.theme.colors.accentTint, in: .capsule)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 32, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 32, style: .continuous)
                    .fill(Color.appSystemBackground)
                    .shadow(color: .black.opacity(0.22), radius: 18, y: -4)
                    .ignoresSafeArea(edges: .bottom)
            )
            .padding(.top, 12)
            .environment(theme)
            .tint(theme.theme.colors.accentTint)
        }
    }
}

#Preview("1 · Large at rest") {
    let turn = DerivedTurn(TurnEditsScenario.large)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            FootprintCard(turn: turn)
        }
    }
}

#Preview("1 · Small at rest") {
    let turn = DerivedTurn(TurnEditsScenario.small)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) {
            FootprintCard(turn: turn)
        }
    }
}

#Preview("1 · Area expanded") {
    let turn = DerivedTurn(TurnEditsScenario.large)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            FootprintCard(turn: turn, selectedAreaID: "RemoteCoder")
        }
    }
}

#Preview("2 · Small at rest") {
    let turn = DerivedTurn(TurnEditsScenario.small)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) {
            EmptyView()
        }
    } statusBar: {
        ComposerGlassDock(turn: turn, mode: .closed)
    }
}

#Preview("2 · Large tray open") {
    let turn = DerivedTurn(TurnEditsScenario.large)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            EmptyView()
        }
        Color.clear.frame(height: 390)
    } statusBar: {
        ComposerGlassDock(turn: turn, mode: .list)
    }
}

#Preview("2 · Diff peek") {
    let turn = DerivedTurn(TurnEditsScenario.large)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) {
            EmptyView()
        }
        Color.clear.frame(height: 290)
    } statusBar: {
        ComposerGlassDock(turn: turn, mode: .diffPeek(fileIndex: 7))
    }
}

#Preview("3 · Small at rest") {
    let turn = DerivedTurn(TurnEditsScenario.small)
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) {
            TurnStamp(turn: turn)
        }
    }
}

#Preview("3 · Large medium sheet") {
    MediumReviewSheetView(TurnEditsScenario.large)
}

#Preview("3 · Large diff sheet") {
    LargeDiffSheetView(TurnEditsScenario.large, startIndex: 7)
}
#endif
