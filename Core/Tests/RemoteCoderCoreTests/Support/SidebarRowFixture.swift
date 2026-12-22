import Foundation
@testable import RemoteCoderCore

func sidebarRow(
    _ threadID: String, at seconds: TimeInterval = 0, activity: CodexGatewayDaemon.ActivityState? = nil,
    isUnread: Bool = false, questionCount: Int? = nil, needsInput: Bool = false,
    isPinned: Bool = false, isAutomation: Bool = false
) -> ConversationSidebarRow {
    let address = ConversationAddress(hostID: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!, threadID: threadID)
    return ConversationSidebarRow(
        id: address.id, address: address, hostName: "Mini", showsHostLabel: false, title: threadID, preview: threadID,
        sidebarDate: Date(timeIntervalSince1970: seconds), dateLabel: "", ageLabel: "", workingDirectory: "~/repo",
        isPinned: isPinned, isUnread: isUnread, isSelected: false, isLoading: false, activity: activity,
        isAutomation: isAutomation, questionCount: questionCount, needsInput: needsInput)
}
