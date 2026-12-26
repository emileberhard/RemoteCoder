struct ChangeTotals: Equatable, Sendable {
    struct Lines: Codable, Hashable, Sendable {
        let additions: Int
        let deletions: Int
    }

    let files: Int
    let lines: Lines?
    let isComplete: Bool

    init(files: Int, lines: Lines?, isComplete: Bool = true) {
        self.files = files
        self.lines = lines
        self.isComplete = isComplete
    }

    init(listed: some Collection<Lines?>, unlistedFiles: Int, unlistedLines: Lines?, isComplete: Bool) {
        files = listed.count + unlistedFiles
        self.isComplete = isComplete
        guard isComplete, unlistedFiles == 0 || unlistedLines != nil else {
            lines = nil
            return
        }
        var additions = unlistedLines?.additions ?? 0
        var deletions = unlistedLines?.deletions ?? 0
        for case let lines? in listed {
            additions += lines.additions
            deletions += lines.deletions
        }
        lines = Lines(additions: additions, deletions: deletions)
    }
}
