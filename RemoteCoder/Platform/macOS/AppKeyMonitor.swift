#if os(macOS)
import AppKit
import WebKit

@MainActor
final class AppKeyMonitor {
    private let zoom: InterfaceZoom
    private var monitor: Any?

    init(zoom: InterfaceZoom) {
        self.zoom = zoom
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.consume(event) ?? false }
            return consumed ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func consume(_ event: NSEvent) -> Bool {
        if let window = event.window { ChatNavigationKeys.cancelFocus(in: window) }
        guard event.type == .keyDown, !(event.window?.firstResponder is ShortcutRecorderButton) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers.contains(.command), modifiers.isDisjoint(with: [.control, .option]),
           let character = event.characters(byApplyingModifiers: modifiers.intersection(.shift)),
           character == "+" || character == "=" {
            zoom.zoomIn()
            return true
        }
        guard let window = event.window, window.isKeyWindow else { return false }
        let responder = window.firstResponder
        if let text = responder as? NSText, text.isEditable {
            guard modifiers.isEmpty, let editor = text as? any ComposerNativeTextEditor,
                  text.string.isEmpty, !editor.isComposing else { return false }
            return ChatNavigationKeys.handle(event, in: window)
        }
        if let view = responder as? NSView {
            for ancestor in sequence(first: view, next: \.superview) {
                if ancestor is WKWebView { return false }
                guard let split = (ancestor as? NSSplitView)?.delegate as? NSSplitViewController else { continue }
                if let inspector = split.splitViewItems.first(where: { $0.behavior == .inspector }), inspector.viewController.isViewLoaded {
                    if view.isDescendant(of: inspector.viewController.view) { return false }
                }
            }
        }
        if modifiers.isEmpty, ChatNavigationKeys.handle(event, in: window) { return true }
        if Self.belongsInComposer(event, modifiers: modifiers, responder: responder) {
            ComposerTextInput.takeFocus(in: window)
        }
        return false
    }

    private static func belongsInComposer(_ event: NSEvent, modifiers: NSEvent.ModifierFlags,
                                          responder: NSResponder?) -> Bool {
        if modifiers == .command { return event.charactersIgnoringModifiers == "v" }
        guard modifiers.isDisjoint(with: [.command, .control]), !(responder is NSTableView),
              let scalar = event.characters?.unicodeScalars.first else { return false }
        return !CharacterSet.whitespacesAndNewlines.contains(scalar)
            && !CharacterSet.controlCharacters.contains(scalar)
            && !(0xF700...0xF8FF).contains(scalar.value)
    }
}
#endif
