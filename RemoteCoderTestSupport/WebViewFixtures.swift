import SwiftUI
import Testing
import WebKit

#if os(iOS)
typealias PlatformView = UIView
typealias PlatformViewController = UIViewController
typealias PlatformHostingController<Content: View> = UIHostingController<Content>
#else
typealias PlatformView = NSView
typealias PlatformViewController = NSViewController
typealias PlatformHostingController<Content: View> = NSHostingController<Content>
#endif

extension HostedWindow {
    static func forWebViews() throws -> HostedWindow {
        #if os(iOS)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        scene.keyWindow?.endEditing(true)
        return HostedWindow(scene: scene)
        #else
        return HostedWindow()
        #endif
    }
}

@MainActor
func webViews(in view: PlatformView) -> [WKWebView] {
    if let page = view as? WKWebView { return [page] }
    return view.subviews.flatMap { webViews(in: $0) }
}

@MainActor
func effectiveOpacity(of view: PlatformView) -> Float {
    var opacity: Float = 1
    var layer: CALayer? = view.layer
    while let current = layer {
        if current.isHidden { return 0 }
        opacity *= current.opacity
        layer = current.superlayer
    }
    return opacity
}

@MainActor
func wait(sourceLocation: SourceLocation = #_sourceLocation, until condition: @MainActor () async throws -> Bool) async throws {
    try #require(try await waitUntil(condition), sourceLocation: sourceLocation)
}
