import SwiftUI

struct ChangeFootprintView: View {
    let footprint: ChangeFootprint
    @Environment(\.reviewPresentation) private var reviews
    @Environment(\.visualScreen) private var screen
    @Environment(\.transcriptRowPresentation) private var presentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localArea: String?

    private var openArea: ChangeFootprint.Area.ID? {
        get { presentation == nil ? localArea : presentation?.openArea }
        nonmutating set {
            if let presentation { presentation.openArea = newValue } else { localArea = newValue }
        }
    }

    var body: some View {
        let opened = footprint.areas.firstIndex { $0.id == openArea }
        VStack(alignment: .leading, spacing: 0) {
            if footprint.showsHeader {
                FootprintHeader(footprint: footprint, drafts: drafts) { open(nil) }
            }
            if footprint.areas.isEmpty {
                if footprint.showsHeader { Divider().padding(.leading, FootprintMetrics.inset) }
                FootprintFileList(files: footprint.files, inArea: false, open: open)
            } else {
                VStack(alignment: .leading, spacing: FootprintMetrics.barGap) {
                    FootprintBar(areas: footprint.areas, opened: opened)
                    WrappingRow(spacing: FootprintMetrics.chipGap) {
                        ForEach(Array(footprint.areas.enumerated()), id: \.element.id) { rank, area in
                            FootprintChip(area: area, rank: rank, isOpen: rank == opened) {
                                openArea = rank == opened ? nil : area.id
                            }
                        }
                    }
                }
                .padding(.horizontal, FootprintMetrics.inset)
                .padding(.bottom, FootprintMetrics.barBottom)
                if let opened {
                    FootprintAreaPanel(area: footprint.areas[opened], rank: opened, open: open)
                        .padding(.horizontal, 8)
                    FootprintReviewAll(footprint: footprint) { open(nil) }
                }
            }
        }
        .appContentSurface(.standard, in: .rect(cornerRadius: 16, style: .continuous))
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: opened)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("change-footprint-\(footprint.turnID)")
    }

    private var drafts: Int {
        guard let model = reviews?.model, let screen,
              model.reviews(conversation: screen.activeSessionID, through: screen.target.gatewayClient) else { return 0 }
        return model.writtenNoteCount(in: Set(footprint.files.map(\.id)))
    }

    private func open(_ file: TurnEdits.File.ID?) {
        guard let screen, let reviews else { return }
        reviews.request = TurnReviewRequest(hostID: screen.hostID, threadID: screen.activeSessionID, footprint: footprint, file: file)
    }
}

enum FootprintMetrics {
    static let inset: CGFloat = 14
    static let headerPadding: CGFloat = 10
    static let barHeight: CGFloat = 7
    static let barGap: CGFloat = 9
    static let barBottom: CGFloat = 12
    static let chipGap: CGFloat = 6
    static let chipPadding = EdgeInsets(top: 5, leading: 9, bottom: 5, trailing: 9)
    static let rowPadding: CGFloat = 9
    static let listedRows = 8
}

private struct FootprintHeader: View {
    let footprint: ChangeFootprint
    let drafts: Int
    let review: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: review) {
            HStack(spacing: 8) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) { title; totals }
                    Spacer(minLength: 0)
                } else {
                    title
                    Spacer(minLength: 0)
                    totals
                }
                FootprintChevron()
            }
            .scaledFont(.subheadline.weight(.semibold))
            .padding(.horizontal, FootprintMetrics.inset)
            .padding(.vertical, FootprintMetrics.headerPadding)
            .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.99))
        .accessibilityLabel(footprint.accessibilitySummary)
        .accessibilityHint("Opens the changes")
        .accessibilityIdentifier("change-footprint-review")
    }

    private var title: some View {
        HStack(spacing: 6) {
            Text(footprint.title).foregroundStyle(.primary)
            if drafts > 0 {
                Label("\(drafts)", systemImage: "text.bubble.fill")
                    .labelIconToTitleSpacing(3)
                    .scaledFont(.caption.monospacedDigit())
                    .foregroundStyle(.tint)
            }
        }
    }

    @ViewBuilder private var totals: some View {
        if let lines = footprint.lines { DiffCounts(additions: lines.additions, deletions: lines.deletions) }
    }
}

private struct FootprintBar: View {
    let areas: [ChangeFootprint.Area]
    let opened: Int?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shares = FootprintSegment.shares(areas.map(\.files.count))
        ZStack {
            ForEach(shares.indices, id: \.self) { rank in
                FootprintSegment(share: shares[rank], isFirst: rank == 0, isLast: rank == shares.count - 1)
                    .fill(FootprintColor(rank: rank, colorScheme: colorScheme).fill)
                    .opacity(opened == nil || opened == rank ? 1 : 0.22)
            }
        }
        .frame(height: FootprintMetrics.barHeight)
        .accessibilityHidden(true)
    }
}

private struct FootprintSegment: Shape {
    let share: Range<CGFloat>
    let isFirst: Bool
    let isLast: Bool

    static func shares(_ counts: [Int]) -> [Range<CGFloat>] {
        let minimum: CGFloat = 0.025
        let total = CGFloat(max(counts.reduce(0, +), 1))
        let weights = counts.map { max(CGFloat($0) / total, minimum) }
        let sum = max(weights.reduce(0, +), 1)
        var start: CGFloat = 0
        return weights.map { weight in
            defer { start += weight / sum }
            return start..<(start + weight / sum)
        }
    }

    func path(in rect: CGRect) -> Path {
        let gap: CGFloat = 2
        let start = rect.minX + rect.width * share.lowerBound + (isFirst ? 0 : gap / 2)
        let end = rect.minX + rect.width * share.upperBound - (isLast ? 0 : gap / 2)
        let round = rect.height / 2, square: CGFloat = 2
        return Path(roundedRect: CGRect(x: start, y: rect.minY, width: max(end - start, 0), height: rect.height),
                    cornerRadii: RectangleCornerRadii(topLeading: isFirst ? round : square, bottomLeading: isFirst ? round : square,
                                                      bottomTrailing: isLast ? round : square, topTrailing: isLast ? round : square))
    }
}

private struct FootprintChip: View {
    let area: ChangeFootprint.Area
    let rank: Int
    let isOpen: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = FootprintColor(rank: rank, colorScheme: colorScheme)
        Button(action: toggle) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isOpen ? color.label : color.fill)
                    .frame(width: 6, height: 6)
                Text(area.name)
                    .foregroundStyle(isOpen ? color.label : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(area.files.count, format: .number)
                    .foregroundStyle(isOpen ? color.label : .secondary)
                    .fixedSize()
            }
            .scaledFont(.caption.weight(.semibold).monospacedDigit())
            .padding(FootprintMetrics.chipPadding)
            .background(isOpen ? color.fill : .appSubtleFill, in: .capsule)
            .contentShape(Rectangle().inset(by: -FootprintMetrics.chipGap / 2))
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure))
        .accessibilityLabel("\(area.name), \(area.files.count == 1 ? "1 file" : "\(area.files.count) files")")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("change-footprint-area-\(rank)")
    }
}

private struct FootprintAreaPanel: View {
    let area: ChangeFootprint.Area
    let rank: Int
    let open: (TurnEdits.File.ID?) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = FootprintColor(rank: rank, colorScheme: colorScheme).fill
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 3, height: 14)
                Text(area.name)
                    .scaledFont(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                FileCount(files: area.files.count)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 0)
                if let lines = area.lines {
                    DiffCounts(additions: lines.additions, deletions: lines.deletions)
                        .scaledFont(.caption.weight(.semibold))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(color.opacity(colorScheme == .dark ? 0.16 : 0.08))
            .accessibilityElement(children: .combine)
            Divider()
            FootprintFileList(files: area.files, inArea: true, open: open)
        }
        .background(Color.appSystemBackground)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(color.opacity(0.32), lineWidth: 1)
        }
    }
}

private struct FootprintFileList: View {
    let files: [ChangeFootprint.File]
    let inArea: Bool
    let open: (TurnEdits.File.ID?) -> Void

    var body: some View {
        let listed = files.count > FootprintMetrics.listedRows ? files.prefix(FootprintMetrics.listedRows - 1) : files[...]
        ForEach(listed) { file in
            if file.id != files.first?.id { Divider().padding(.leading, 40) }
            FootprintFileRow(file: file, folder: inArea ? file.directoryInArea : file.directory) { open(file.id) }
        }
        if listed.count < files.count {
            Divider().padding(.leading, 40)
            Button { open(files[listed.count].id) } label: {
                Text("\(files.count - listed.count) more")
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.tint)
                    .padding(.leading, 40)
                    .padding(.vertical, FootprintMetrics.rowPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.99))
        }
    }
}

private struct FootprintFileRow: View {
    let file: ChangeFootprint.File
    let folder: String
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ChangeKindBadge(kind: file.kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name)
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.middle)
                    if !folder.isEmpty {
                        Text(folder)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    if dynamicTypeSize.isAccessibilitySize { counts }
                }
                Spacer(minLength: 0)
                if !dynamicTypeSize.isAccessibilitySize { counts }
                FootprintChevron()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, FootprintMetrics.rowPadding)
            .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.99))
        .accessibilityLabel(file.accessibilitySummary)
        .accessibilityHint("Opens the diff")
        .accessibilityIdentifier("change-footprint-file")
    }

    @ViewBuilder private var counts: some View {
        if let lines = file.lines {
            FileLineCounts(lines: lines)
                .scaledFont(.caption.weight(.medium))
                .fixedSize()
        }
    }
}

private struct FootprintReviewAll: View {
    let footprint: ChangeFootprint
    let review: () -> Void

    var body: some View {
        Button(action: review) {
            HStack(spacing: 4) {
                Text("Review all \(footprint.title)")
                Image(systemName: "chevron.right").scaledFont(.caption2.weight(.semibold))
            }
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(.tint)
            .padding(.horizontal, FootprintMetrics.inset)
            .padding(.top, 13)
            .padding(.bottom, 12)
            .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityIdentifier("change-footprint-review-all")
    }
}

private struct FootprintChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .scaledFont(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

struct ChangeKindBadge: View {
    let kind: TurnEdits.File.Kind
    @InterfaceScaledMetric(relativeTo: .caption2) private var side: CGFloat = 18

    var body: some View {
        let (letter, color): (String, Color?) = switch kind {
        case .added: ("A", DiffPalette.added)
        case .edited: ("M", nil)
        case .deleted: ("D", DiffPalette.removed)
        }
        Text(letter)
            .scaledFont(.caption2.weight(.bold).monospaced())
            .foregroundStyle(color ?? .secondary)
            .frame(width: side, height: side)
            .background(color?.opacity(0.14) ?? .appSubtleFill, in: .rect(cornerRadius: 4))
            .accessibilityHidden(true)
    }
}

struct FileLineCounts: View {
    let lines: ChangeTotals.Lines

    var body: some View {
        HStack(spacing: 4) {
            if lines.additions > 0 || lines.deletions == 0 {
                Text("+\(lines.additions)").foregroundStyle(DiffPalette.added)
            }
            if lines.deletions > 0 {
                Text("−\(lines.deletions)").foregroundStyle(DiffPalette.removed)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(lines.additions) added, \(lines.deletions) removed")
    }
}

struct FootprintColor {
    let fill: Color
    let label: Color

    init(rank: Int, colorScheme: ColorScheme) {
        let ramp = colorScheme == .dark ? Self.dark : Self.light
        let rank = min(rank, ramp.count - 1)
        fill = ramp[rank]
        label = colorScheme == .light && rank < 2 ? .white : .black
    }

    private static let light = [
        Color(red: 0.22, green: 0.30, blue: 0.62), Color(red: 0.17, green: 0.46, blue: 0.84), Color(red: 0.24, green: 0.66, blue: 0.84),
        Color(red: 0.51, green: 0.58, blue: 0.78), Color(red: 0.64, green: 0.67, blue: 0.72),
    ]
    private static let dark = [
        Color(red: 0.45, green: 0.53, blue: 0.93), Color(red: 0.36, green: 0.63, blue: 0.98), Color(red: 0.36, green: 0.76, blue: 0.91),
        Color(red: 0.62, green: 0.68, blue: 0.86), Color(red: 0.60, green: 0.63, blue: 0.69),
    ]
}

struct WrappingRow: Layout {
    let spacing: CGFloat

    func makeCache(subviews: Subviews) -> [CGSize] { subviews.map { $0.sizeThatFits(.unspecified) } }

    func updateCache(_ cache: inout [CGSize], subviews: Subviews) { cache = makeCache(subviews: subviews) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        arrange(cache, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        for (subview, frame) in zip(subviews, arrange(cache, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ sizes: [CGSize], width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, used: CGFloat = 0
        for size in sizes {
            let size = CGSize(width: min(size.width, width), height: size.height)
            if x > 0, x + size.width > width {
                x = 0
                y += line + spacing
                line = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            used = max(used, x + size.width)
            x += size.width + spacing
            line = max(line, size.height)
        }
        return (frames, CGSize(width: used, height: y + line))
    }
}

extension ChangeFootprint {
    var showsHeader: Bool { fileCount > 1 || !isComplete }

    var title: String {
        if isComplete { return fileCount == 1 ? "1 file" : "\(fileCount) files" }
        return "\(fileCount)+ files"
    }

    var accessibilitySummary: String {
        let count = fileCount == 1 ? "1 file" : "\(fileCount) files"
        let lines = lines.map { ", \($0.additions) added, \($0.deletions) removed" } ?? ""
        return (isComplete ? count : "At least \(count)") + lines
    }

    func estimatedHeight(width: CGFloat, scale: CGFloat) -> CGFloat {
        let scale = scale * TypeMetrics.bodyPointSize / 17
        let title = 18 * scale, caption = 14 * scale
        let header = showsHeader ? title + 2 * FootprintMetrics.headerPadding : 0
        guard !areas.isEmpty else {
            return files.reduce(header) { height, file in
                height + title + (file.directory.isEmpty ? 0 : caption + 1) + 2 * FootprintMetrics.rowPadding
            }
        }
        let available = width - 2 * FootprintMetrics.inset
        var lines: CGFloat = 1, x: CGFloat = 0
        for area in areas {
            let characters = CGFloat(area.name.count + 2 + String(area.files.count).count)
            let chip = min(available, 11 + characters * 6.2 * scale + 2 * FootprintMetrics.chipPadding.leading)
            if x > 0, x + chip > available { lines += 1; x = 0 }
            x += chip + FootprintMetrics.chipGap
        }
        let chip = caption + 2 * FootprintMetrics.chipPadding.top
        return header + FootprintMetrics.barHeight + FootprintMetrics.barGap + lines * (chip + FootprintMetrics.chipGap)
            - FootprintMetrics.chipGap + FootprintMetrics.barBottom
    }
}

extension ChangeFootprint.File {
    var accessibilitySummary: String {
        let change = switch kind {
        case .added: "added"
        case .edited: "edited"
        case .deleted: "deleted"
        }
        let folder = directory.isEmpty ? "" : ", in \(directory)"
        let lines = lines.map { ", \($0.additions) added, \($0.deletions) removed" } ?? ""
        return "\(name), \(change)\(folder)\(lines)"
    }
}
