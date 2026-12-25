#if DEBUG
import SwiftUI
import WidgetKit

private typealias State = RemoteCoderActiveTasksAttributes.ContentState

private let host = UUID()

private extension RemoteCoderActiveTasksAttributes {
    static let fixture = RemoteCoderActiveTasksAttributes(startedAt: .now, coordinatorID: host)
}

private extension State {
    static let mixed = State(
        running: [("Faster iOS app and perf loop", 12)],
        activeTaskCount: 2,
        attention: [("Stretch assistant", .question, 4), ("Review transcription pull request", .finishedUnread, 31)],
        attentionCount: 2)
    static let onlyRunning = State(
        running: [("Faster iOS app and perf loop", 72)], activeTaskCount: 1, attention: [], attentionCount: 0)
    static let busy = State(
        running: [],
        activeTaskCount: 3,
        attention: [
            ("Stretch assistant", .question, 4),
            ("Review transcription pull request", .finishedUnread, 31),
            ("Mumla dictionary adds and sync", .finishedUnread, 58),
        ],
        attentionCount: 6,
        unavailableHostIDs: [UUID()])
    static let disconnected = State(
        running: [("Faster iOS app and perf loop", 72)], activeTaskCount: 1, attention: [], attentionCount: 0,
        unavailableHostIDs: [host])
    static let withoutRows = State(running: nil, activeTaskCount: 2, attention: [], attentionCount: 0,
        unavailableHostIDs: [UUID()])

    init(
        running: [(String, Double)]?, activeTaskCount: Int, attention: [(String, Attention.Reason, Double)],
        attentionCount: Int, unavailableHostIDs: [UUID] = []
    ) {
        let ago = { (minutes: Double) in Date.now.timeIntervalSince1970 - minutes * 60 }
        self.init(
            activeTaskCount: activeTaskCount,
            running: running?.map { Running(hostID: host, threadID: $0.0, title: $0.0, startedAtUnixSeconds: ago($0.1)) },
            attention: attention.map {
                Attention(hostID: host, threadID: $0.0, title: $0.0, reason: $0.1, completedAtUnixSeconds: ago($0.2))
            },
            attentionCount: attentionCount,
            unavailableHostIDs: unavailableHostIDs,
            updatedAtUnixSeconds: ago(0))
    }
}

#Preview("Waiting and running", as: .content, using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.mixed
}

#Preview("Only running", as: .content, using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.onlyRunning
}

#Preview("Busy", as: .content, using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.busy
}

#Preview("Running on an unavailable host", as: .content, using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.disconnected
}

#Preview("Older gateway", as: .content, using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.withoutRows
}

#Preview("Expanded waiting and running", as: .dynamicIsland(.expanded), using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.mixed
}

#Preview("Expanded busy", as: .dynamicIsland(.expanded), using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.busy
}

#Preview("Compact", as: .dynamicIsland(.compact), using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.mixed
}

#Preview("Compact running", as: .dynamicIsland(.compact), using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.onlyRunning
}

#Preview("Minimal", as: .dynamicIsland(.minimal), using: RemoteCoderActiveTasksAttributes.fixture) {
    RemoteCoderActiveTasksWidget()
} contentStates: {
    State.busy
}
#endif
