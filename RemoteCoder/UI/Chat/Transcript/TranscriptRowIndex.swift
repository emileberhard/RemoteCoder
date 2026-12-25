import OSLog
import SwiftUI

struct TranscriptRowIndex {
    struct Row: Equatable {
        enum Role: Equatable { case content, reading, bottom }
        let id: String
        let role: Role
        let startsTurn: Bool
        let mountCost: Int
        fileprivate(set) var minY: CGFloat
        fileprivate(set) var height: CGFloat
        var maxY: CGFloat { minY + height }
    }

    typealias PreservationAnchor = TranscriptReadingAnchor

    private static let logger = AppLogger(category: "Transcript")
    private var rows: [Row]
    private let positions: [String: Int]
    private let longRunwayStart: Int
    private(set) var latestEnd: CGFloat?

    init?(rows: [Row], bounds: CGRect, following previous: TranscriptRowIndex?) {
        let span = PerfBuild.span("native.index"); defer { span.end() }
        guard bounds.minY.isFinite, bounds.maxY.isFinite, bounds.width.isFinite,
              bounds.width > 0, bounds.height.isFinite, bounds.height >= 0 else {
            Self.reject("invalid document dimensions")
            return nil
        }
        let known = previous.flatMap { previous in
            previous.rows.count == rows.count && zip(previous.rows, rows).allSatisfy { $0.id == $1.id } ? previous.positions : nil
        }
        var positions = known ?? [:]
        var previousEnd = bounds.minY
        for (position, row) in rows.enumerated() {
            guard row.minY.isFinite, row.height.isFinite, row.height >= 0 else {
                Self.reject("invalid row dimensions at \(position): \(row.minY), height \(row.height)")
                return nil
            }
            guard row.minY >= previousEnd else {
                Self.reject("overlapping row at \(position): \(row.minY) < \(previousEnd)")
                return nil
            }
            guard row.maxY <= bounds.maxY else {
                Self.reject("row exceeds document at \(position): \(row.maxY) > \(bounds.maxY), top \(bounds.minY), height \(bounds.height)")
                return nil
            }
            guard known != nil || positions.updateValue(position, forKey: row.id) == nil else {
                Self.reject("duplicate row identity")
                return nil
            }
            previousEnd = row.maxY
        }
        self.rows = rows
        self.positions = positions
        longRunwayStart = Self.longRunwayStart(in: rows)
        latestEnd = rows.last(where: { $0.role != .bottom })?.maxY
    }

    #if os(iOS)
    mutating func resize(_ measurements: [String: CGFloat], keeping anchor: String?, scale: CGFloat) -> Bool {
        guard let anchor, let fixed = positions[anchor], scale > 0,
              measurements.values.allSatisfy({ $0 >= 0 && ($0 * scale).isFinite }) else { return false }
        var prefixEnd = 0
        var suffixStart = rows.count
        for (id, measurement) in measurements {
            let height = (measurement * scale).rounded(.up) / scale
            guard let position = positions[id] else { preconditionFailure("Measured row missing from unchanged index") }
            guard rows[position].height != height else { continue }
            rows[position].height = height
            if position < fixed {
                prefixEnd = max(prefixEnd, position + 1)
            } else {
                suffixStart = min(suffixStart, position + 1)
            }
        }
        for position in (0..<prefixEnd).reversed() {
            rows[position].minY = rows[position + 1].minY - TranscriptLayout.spacing - rows[position].height
        }
        for position in suffixStart..<rows.count {
            rows[position].minY = rows[position - 1].maxY + TranscriptLayout.spacing
        }
        latestEnd = rows.last?.maxY
        return true
    }
    #endif

    private static func longRunwayStart(in rows: [Row]) -> Int {
        var turns = 0
        var cost = 0
        for (position, row) in rows.enumerated() {
            guard TranscriptRow.runwayIsShort(turns: turns, cost: cost) else { return position }
            turns += row.startsTurn ? 1 : 0
            cost += row.mountCost
        }
        return rows.count
    }

    private static func reject(_ reason: String) {
        PerfBuild.count("native.indexRejected")
        logger.error("Rejected transcript placement: \(reason)")
    }

    struct Visibility {
        let ids: Set<String>
        let isRunwayShort: Bool?
    }

    func visibility(in viewport: CGRect) -> Visibility {
        var ids: Set<String> = []
        var isRunwayShort: Bool?
        for position in intersecting(viewport).indices {
            let row = rows[position]
            guard row.role != .bottom else { continue }
            let intersection = min(row.maxY, viewport.maxY) - max(row.minY, viewport.minY)
            if intersection > 0, intersection >= 0.01 * min(row.height, viewport.height) {
                if isRunwayShort == nil { isRunwayShort = position < longRunwayStart }
                ids.insert(row.id)
            }
        }
        return Visibility(ids: ids, isRunwayShort: isRunwayShort)
    }

    func preservationAnchor(in viewport: CGRect, among hostedIDs: Set<String>, layout: TranscriptReadingLayout?) -> PreservationAnchor? {
        guard viewport.height > 0 else { return nil }
        let visible = intersecting(viewport).filter { hostedIDs.contains($0.id) }
        guard let row = visible.first(where: { $0.role == .reading && $0.height > 0 })
                ?? visible.first(where: { $0.role != .bottom && $0.height > 0 }) else { return nil }
        return PreservationAnchor(rowID: row.id,
            frame: CGRect(x: viewport.minX, y: row.minY, width: viewport.width, height: row.height),
            viewport: viewport, layout: layout)
    }

    func origin(preserving anchor: PreservationAnchor, viewport: CGRect) -> CGFloat? {
        guard let position = positions[anchor.rowID] else { return nil }
        let row = rows[position]
        return anchor.origin(rowMinY: row.minY, viewportHeight: viewport.height)
    }

    func origin(restoring anchor: PreservationAnchor, viewport: CGRect, layout: TranscriptReadingLayout) -> CGFloat? {
        guard let position = positions[anchor.rowID] else { return nil }
        let row = rows[position]
        return anchor.restoredOrigin(in: CGRect(x: 0, y: row.minY, width: layout.columnWidth, height: row.height),
            viewport: viewport, layout: layout)
    }

    func origin(reflowing anchor: PreservationAnchor, viewport: CGRect) -> CGFloat? {
        guard let position = positions[anchor.rowID] else { return nil }
        let row = rows[position]
        return row.minY + anchor.rowFraction * row.height - anchor.viewportFraction * viewport.height
    }

    func origin(for id: String, anchor: UnitPoint?, viewport: CGRect) -> CGFloat? {
        guard let position = positions[id] else { return nil }
        let row = rows[position]
        if let anchor { return row.minY + anchor.y * (row.height - viewport.height) }
        if row.minY < viewport.minY { return row.minY }
        if row.maxY > viewport.maxY { return max(row.minY, row.maxY - viewport.height) }
        return viewport.minY
    }

    var first: Row? { rows.first }
    var last: Row? { rows.last }
    func row(after y: CGFloat) -> Row? {
        let position = firstRow(endingAfter: y)
        return rows.indices.contains(position + 1) ? rows[position + 1] : nil
    }

    func row(for id: String) -> Row? { positions[id].map { rows[$0] } }
    func rows(in viewport: CGRect) -> ArraySlice<Row> { intersecting(viewport) }

    func rowID(at y: CGFloat) -> String? {
        let position = firstRow(endingAfter: y)
        guard position < rows.count, rows[position].minY <= y, rows[position].role != .bottom else { return nil }
        return rows[position].id
    }

    private func firstRow(endingAfter y: CGFloat) -> Int {
        var lower = 0
        var upper = rows.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if rows[middle].maxY <= y { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    private func intersecting(_ viewport: CGRect) -> ArraySlice<Row> {
        let start = firstRow(endingAfter: viewport.minY)
        var end = start
        while end < rows.count, rows[end].minY < viewport.maxY { end += 1 }
        return rows[start..<end]
    }
}
