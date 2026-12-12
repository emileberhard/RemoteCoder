import SwiftUI
import UIKit

struct DrawerRowPress: UIGestureRecognizerRepresentable {
    let menu: ScrollItemContextMenu<ConversationAddress>
    let motion: DrawerMotion?
    let reduceMotion: Bool

    func makeUIGestureRecognizer(context: Context) -> Contact {
        let contact = Contact()
        contact.press = self
        contact.cancelsTouchesInView = false
        contact.delaysTouchesEnded = false
        contact.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        return contact
    }

    func updateUIGestureRecognizer(_ contact: Contact, context: Context) {
        contact.press = self
        if motion == nil || menu.liftedID != nil { contact.finish() }
    }

    final class Contact: UIGestureRecognizer {
        var press: DrawerRowPress?
        private weak var row: UIView?
        private weak var motion: DrawerMotion?
        private var start = CGPoint.zero

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard row == nil, touches.count == 1, let touch = touches.first, let press,
                  let motion = press.motion, motion.restingOpen == true,
                  let anchor = press.menu.row(at: touch) else {
                state = .failed
                return
            }
            HapticService.shared.play(.buttonPress)
            start = touch.location(in: nil)
            row = anchor
            anchor.layer.cornerRadius = anchor.content.cornerRadius
            anchor.backgroundColor = UIColor.label.withAlphaComponent(0.13)
            if !press.reduceMotion {
                self.motion = motion
                motion.pressRow()
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let point = touches.first?.location(in: nil) else { return }
            if hypot(point.x - start.x, point.y - start.y) > 8 { state = .failed }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
        }

        override func reset() {
            finish()
            super.reset()
        }

        func finish() {
            row?.backgroundColor = .clear
            row = nil
            motion?.releaseRow()
            motion = nil
        }
    }
}
