import SwiftUI
import UIKit

struct DrawerRowPress: UIGestureRecognizerRepresentable {
    let menu: ScrollItemContextMenu<ConversationAddress>
    let motion: DrawerMotion?
    let reduceMotion: Bool

    func makeUIGestureRecognizer(context: Context) -> Contact {
        let contact = Contact()
        contact.press = self
        contact.minimumPressDuration = 0.28
        contact.allowableMovement = 8
        contact.delaysTouchesEnded = false
        contact.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        return contact
    }

    func updateUIGestureRecognizer(_ contact: Contact, context: Context) {
        contact.press = self
    }

    func handleUIGestureRecognizerAction(_ contact: Contact, context: Context) {
        guard contact.state == .began else { return }
        contact.releaseRow()
        guard let row = contact.row, row.window != nil, row.content.id == contact.address else { return }
        menu.presentActions(for: row, at: contact.location(in: row))
    }

    final class Contact: UILongPressGestureRecognizer {
        var press: DrawerRowPress?
        weak var row: ScrollItemMenuAnchor<ConversationAddress>.AnchorView?
        var address: ConversationAddress?
        private weak var motion: DrawerMotion?
        private var isLit = false
        private var lifted = false

        override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard row == nil, touches.count == 1, let touch = touches.first, let press,
                  let anchor = press.menu.row(at: touch) else {
                state = .failed
                return
            }
            row = anchor
            address = anchor.content.id
            press.menu.directPress = self
            super.touchesBegan(touches, with: event)
            guard let motion = press.motion, motion.acceptsRowPress else { return }
            isLit = true
            anchor.layer.removeAnimation(forKey: "backgroundColor")
            anchor.layer.cornerRadius = anchor.content.cornerRadius
            anchor.backgroundColor = UIColor.label.withAlphaComponent(0.13)
            if !press.reduceMotion {
                self.motion = motion
                motion.pressRow()
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            lifted = true
            super.touchesEnded(touches, with: event)
        }

        override func reset() {
            releaseRow()
            lifted = false
            if press?.menu.directPress === self { press?.menu.directPress = nil }
            row = nil
            address = nil
            super.reset()
        }

        func releaseRow() {
            motion?.releaseRow()
            motion = nil
            guard isLit, let row else { return }
            isLit = false
            UIView.animate(withDuration: 0.12, delay: lifted ? DrawerMotion.closingDuration : 0,
                           options: [.curveEaseOut, .allowUserInteraction]) { row.backgroundColor = .clear }
        }
    }
}
