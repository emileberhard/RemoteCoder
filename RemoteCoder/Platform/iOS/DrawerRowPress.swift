import SwiftUI
import UIKit

struct DrawerRowPress: UIGestureRecognizerRepresentable {
    let menu: DrawerActionMenu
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
        let point = contact.location(in: nil)
        switch contact.state {
        case .began:
            contact.releaseRow()
            guard let row = contact.row, row.window != nil, row.content.id == contact.address else { return }
            contact.session = menu.present(row.content, at: point)
        case .changed:
            contact.session?.move(to: point)
        case .ended:
            if let session = contact.session { menu.release(session, at: point) }
        case .cancelled:
            if let session = contact.session, menu.session === session { menu.dismiss() }
        default:
            break
        }
    }

    final class Contact: UILongPressGestureRecognizer {
        var press: DrawerRowPress?
        weak var row: ScrollItemMenuAnchor<ConversationAddress>.AnchorView?
        weak var session: DrawerActionMenu.Session?
        var address: ConversationAddress?
        private weak var motion: DrawerMotion?

        override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard row == nil, touches.count == 1, let touch = touches.first, let press,
                  let anchor = press.menu.rows.row(at: touch) else {
                state = .failed
                return
            }
            row = anchor
            address = anchor.content.id
            press.menu.rows.directPress = self
            super.touchesBegan(touches, with: event)
            guard let motion = press.motion, motion.acceptsRowPress else { return }
            HapticService.shared.play(.buttonPress)
            anchor.layer.cornerRadius = anchor.content.cornerRadius
            anchor.backgroundColor = UIColor.label.withAlphaComponent(0.13)
            if !press.reduceMotion {
                self.motion = motion
                motion.pressRow()
            }
        }

        override func reset() {
            releaseRow()
            if press?.menu.rows.directPress === self { press?.menu.rows.directPress = nil }
            row = nil
            address = nil
            session = nil
            super.reset()
        }

        func releaseRow() {
            row?.backgroundColor = .clear
            motion?.releaseRow()
            motion = nil
        }
    }
}
