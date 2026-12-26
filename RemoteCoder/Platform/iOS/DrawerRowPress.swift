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
        private static let highlightDelay = Duration.milliseconds(50)
        private static let stillTouchTolerance: CGFloat = 2
        private weak var motion: DrawerMotion?
        private var lighting: Task<Void, Never>?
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
            let start = touch.location(in: nil)
            lighting = Task { [weak self] in
                try? await Task.sleep(for: Self.highlightDelay, tolerance: .zero)
                guard !Task.isCancelled, let self else { return }
                let current = touch.location(in: nil)
                guard hypot(current.x - start.x, current.y - start.y) <= Self.stillTouchTolerance else { return }
                lightRow()
                if !press.reduceMotion {
                    self.motion = motion
                    motion.pressRow()
                }
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            lifted = true
            if lighting != nil { lightRow() }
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

        private func lightRow() {
            lighting?.cancel()
            lighting = nil
            guard let row else { return }
            isLit = true
            row.layer.removeAnimation(forKey: "backgroundColor")
            row.layer.cornerRadius = row.content.cornerRadius
            row.backgroundColor = UIColor.label.withAlphaComponent(0.13)
        }

        func releaseRow() {
            lighting?.cancel()
            lighting = nil
            motion?.releaseRow()
            motion = nil
            guard isLit, let row else { return }
            isLit = false
            UIView.animate(withDuration: 0.12, delay: lifted ? DrawerMotion.closingDuration : 0,
                           options: [.curveEaseOut, .allowUserInteraction]) { row.backgroundColor = .clear }
        }
    }
}
