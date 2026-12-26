import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@MainActor
struct DrawerRowPressTests {
    @Test func aRowStaysPlainAtTouchDownAndLightsWhenAQuickTapLifts() throws {
        let menu = ScrollItemContextMenu<ConversationAddress>()
        let row = ScrollItemMenuAnchor<ConversationAddress>.AnchorView(menu: menu, content: ScrollItemMenuContent(
            id: ConversationAddress(hostID: UUID(), threadID: "chat"), items: [],
            preview: ControlPeekPreview(symbol: "text.bubble", title: "Chat", subtitle: "", detail: ""), cornerRadius: 14))
        let controller = UIViewController()
        let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        row.frame = CGRect(x: 0, y: 0, width: 300, height: 60)
        controller.view.addSubview(list)
        list.addSubview(row)
        let window = HostedWindow(scene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.show(controller)
        defer { window.close() }

        let motion = DrawerMotion(isOpen: true)
        let contact = DrawerRowPress.Contact()
        contact.press = DrawerRowPress(menu: menu, motion: motion, reduceMotion: false)
        list.addGestureRecognizer(contact)

        contact.touchesBegan([RowTouch()], with: UIEvent())
        #expect(contact.row === row)
        #expect(row.backgroundColor == nil)
        #expect(motion.progress == 1)
        contact.touchesEnded([RowTouch()], with: UIEvent())
        #expect(row.backgroundColor?.cgColor.alpha == 0.13)
        #expect(motion.progress == 1)
    }
}

private final class RowTouch: UITouch {
    override func location(in view: UIView?) -> CGPoint { CGPoint(x: 40, y: 30) }
}
