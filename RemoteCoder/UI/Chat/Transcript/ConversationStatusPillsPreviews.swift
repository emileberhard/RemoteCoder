#if DEBUG
import SwiftUI

private struct StatusPillsSample {
    let changes: ChangesPillContent
    let agents: ConversationAgentRoster
}

private struct StatusPillsFixture: View {
    let samples: [StatusPillsSample]
    @State private var theme = AppThemeStore()
    @State private var changes = ChangeReviewFixture.client().map {
        ChangeReviewFixture.summaryModel(view: .standard, summary: nil, client: $0)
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
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { ThemedAppBackground() }
        .environment(theme)
    }
}

private func roster(count: Int, working: Bool) -> ConversationAgentRoster {
    let agents = (0..<count).map { index -> String in
        let state = working && index == 0 ? "working" : "completed"
        return #"{"id":"agent-\#(index)","ownerThreadId":"root","threadId":"agent-\#(index)","title":"Agent \#(index)","state":"\#(state)","lastActiveAt":\#(index),"capabilities":{"openConversation":true,"stop":false}}"#
    }
    do {
        return ConversationAgentRoster(agents: try JSONDecoder().decode(
            [ConversationAgent].self, from: Data("[\(agents.joined(separator: ","))]".utf8)))
    } catch {
        preconditionFailure("Agent fixture does not decode: \(error)")
    }
}

private func totals(files: Int, additions: Int, deletions: Int, unlistedFiles: Int = 0) -> ChangeTotals {
    ChangeTotals(counted: (0..<files).map { index -> ChangeTotals.Lines? in
        ChangeTotals.Lines(additions: index == 0 ? additions : 0, deletions: index == 0 ? deletions : 0)
    }, unlistedFiles: unlistedFiles, isComplete: true)
}

private let samples = [
    StatusPillsSample(changes: ChangesPillContent(view: .standard, count: .known(totals(files: 14, additions: 207, deletions: 24))),
                      agents: roster(count: 13, working: true)),
    StatusPillsSample(changes: ChangesPillContent(view: .standard, count: .known(totals(files: 1, additions: 1, deletions: 0))),
                      agents: roster(count: 1, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .known(totals(files: 40, additions: 36_000, deletions: 16_480))),
                      agents: roster(count: 4, working: true)),
    StatusPillsSample(changes: ChangesPillContent(view: .standard, count: .known(totals(files: 2, additions: 0, deletions: 0))),
                      agents: roster(count: 2, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .lastTurn, count: .unknown),
                      agents: roster(count: 2, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .since(ChangesAnchor(turnID: "turn-2", boundary: .end)),
                                                  since: TurnChanges.Since(anchor: ChangesAnchor(turnID: "turn-2", boundary: .end),
                                                                           atMs: Int64(Date.now.timeIntervalSince1970 * 1_000), turns: 0),
                                                  count: .known(totals(files: 0, additions: 0, deletions: 0))),
                      agents: roster(count: 3, working: false)),
    StatusPillsSample(changes: ChangesPillContent(view: .git(.unstaged),
                                                  count: .known(totals(files: 1, additions: 3, deletions: 1, unlistedFiles: 2))),
                      agents: roster(count: 1, working: true)),
    StatusPillsSample(changes: ChangesPillContent(view: .since(ChangesAnchor(turnID: "gone", boundary: .end)), count: .startMissing),
                      agents: roster(count: 6, working: false)),
]

#Preview("Dark") {
    StatusPillsFixture(samples: samples)
        .preferredColorScheme(.dark)
}

#Preview("Light") {
    StatusPillsFixture(samples: samples)
        .preferredColorScheme(.light)
}
#endif
