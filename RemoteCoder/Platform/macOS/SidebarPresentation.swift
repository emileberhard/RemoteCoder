#if os(macOS)
import SwiftUI

enum SidebarPresentation {
    static let ranking: ConversationDrawerArrangement.Ranking = .live
    static let projectRowLimit: Int? = nil

    static func isPersistent(sizeClass: UserInterfaceSizeClass?) -> Bool { true }
}
#endif
