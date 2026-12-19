#if DEBUG
import SwiftUI

private struct StatusPillsSample {
    let changes: ChangesPillContent
    let agents: ConversationAgentRoster
    var visuals = VisualCatalog.empty
}

private struct StatusPillsFixture: View {
    let samples: [StatusPillsSample]
    var showsVisualList = false
    @State private var theme = AppThemeStore()
    @State private var changes = ChangeReviewFixture.client().map {
        ChangeReviewFixture.summaryModel(view: .lastTurn, summary: nil, client: $0)
    }

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                HStack(spacing: 8) {
                    if let changes {
                        ChangesPill(changes: changes, content: sample.changes, action: {})
                    }
                    SubagentsPill(roster: sample.agents, isExpanded: false, action: {})
                        .layoutPriority(1)
                    if !sample.visuals.visuals.isEmpty {
                        VisualsPill(catalog: sample.visuals, isExpanded: showsVisualList, action: {})
                            .layoutPriority(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .top) {
                    if showsVisualList {
                        Color.clear
                            .frame(height: 0)
                            .overlay(alignment: .bottom) {
                                VisualList(catalog: sample.visuals, onOpen: { _, _ in })
                                    .padding(.bottom, 6)
                            }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { ThemedAppBackground() }
        .environment(theme)
    }
}

private let sessionVisuals = PreviewFixtures.visuals([("Compact status pills", versions: 3), ("Fleet load", versions: 1),
                                      ("Release pipeline timings", versions: 2), ("Voice latency breakdown", versions: 1),
                                      ("Drawer header options", versions: 4)], complete: true)

private let samples = [
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .known(PreviewFixtures.totals(files: 14, additions: 207, deletions: 24))),
                      agents: PreviewFixtures.roster(count: 13, working: true), visuals: sessionVisuals),
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .known(PreviewFixtures.totals(files: 40, additions: 36_000, deletions: 16_480))),
                      agents: PreviewFixtures.roster(count: 12, working: true),
                      visuals: PreviewFixtures.visuals([("Release plan", versions: 1)], complete: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .known(PreviewFixtures.totals(files: 1, additions: 1, deletions: 0))),
                      agents: PreviewFixtures.roster(count: 1, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .known(PreviewFixtures.totals(files: 40, additions: 36_000, deletions: 16_480))),
                      agents: PreviewFixtures.roster(count: 4, working: true)),
    StatusPillsSample(changes: ChangesPillContent(view: .branch, count: .known(PreviewFixtures.totals(files: 2, additions: 0, deletions: 0))),
                      agents: PreviewFixtures.roster(count: 2, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .unknown),
                      agents: PreviewFixtures.roster(count: 2, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .since(ChangesAnchor(turnID: "turn-2", boundary: .end)),
                                                  since: TurnChanges.Since(anchor: ChangesAnchor(turnID: "turn-2", boundary: .end),
                                                                           atMs: Int64(Date.now.timeIntervalSince1970 * 1_000), turns: 0),
                                                  count: .known(PreviewFixtures.totals(files: 0, additions: 0, deletions: 0))),
                      agents: PreviewFixtures.roster(count: 3, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .git(.unstaged),
                                                  count: .known(PreviewFixtures.totals(files: 1, additions: 3, deletions: 1, unlistedFiles: 2))),
                      agents: PreviewFixtures.roster(count: 1, working: true)),
    StatusPillsSample(changes: ChangesPillContent(view: .since(ChangesAnchor(turnID: "gone", boundary: .end)), count: .startMissing),
                      agents: PreviewFixtures.roster(count: 6, working: false)),
]

#Preview("Dark") {
    StatusPillsFixture(samples: samples)
        .preferredColorScheme(.dark)
}

#Preview("Light") {
    StatusPillsFixture(samples: samples)
        .preferredColorScheme(.light)
}

#Preview("Visuals open") {
    StatusPillsFixture(samples: Array(samples.prefix(1)), showsVisualList: true)
        .preferredColorScheme(.dark)
}
#endif
