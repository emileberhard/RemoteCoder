import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
struct ChatNavigationKeys {
    typealias Handler = (ConversationSidebarNavigation.Key) -> Bool
    let model: ChatWindowModel
    let navigate: Handler
    private static let windows = NSMapTable<NSObject, KeyView>.weakToWeakObjects()

    #if os(macOS)
    final class KeyView: NSView {
        weak var model: ChatWindowModel?
        var navigate: Handler?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { windows.setObject(self, forKey: window) }
        }
    }

    static func cancelFocus(in window: NSWindow) {
        windows.object(forKey: window)?.model?.cancelComposerFocus()
    }

    static func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let input = event.characters,
              let key = ConversationSidebarNavigation.Key(input: input, up: String(KeyEquivalent.upArrow.character),
                                                          down: String(KeyEquivalent.downArrow.character)) else { return false }
        if case .move = key, window.firstResponder is NSTableView { return false }
        return windows.object(forKey: window)?.navigate?(key) == true
    }
    #else
    final class KeyView: UIView {
        var navigate: Handler?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { windows.setObject(self, forKey: window) }
        }
    }

    static func handle(_ press: UIPress, in window: UIWindow) -> Bool {
        guard let input = press.key, input.modifierFlags.isDisjoint(with: [.command, .control, .alternate, .shift]),
              let key = ConversationSidebarNavigation.Key(input: input.charactersIgnoringModifiers,
                                                          up: UIKeyCommand.inputUpArrow, down: UIKeyCommand.inputDownArrow),
              window.rootViewController?.presentedViewController == nil else { return false }
        return windows.object(forKey: window)?.navigate?(key) == true
    }
    #endif
}

#if os(macOS)
extension ChatNavigationKeys: NSViewRepresentable {
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) {
        view.model = model
        view.navigate = navigate
    }
}
#else
extension ChatNavigationKeys: UIViewRepresentable {
    func makeUIView(context: Context) -> KeyView { KeyView() }
    func updateUIView(_ view: KeyView, context: Context) { view.navigate = navigate }
}
#endif
