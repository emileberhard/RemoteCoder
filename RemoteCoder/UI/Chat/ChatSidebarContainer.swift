import SwiftUI

#if os(macOS)
@MainActor
struct ChatColumnFit {
    nonisolated static let sidebarMinimum: CGFloat = 240
    nonisolated static let detailMinimum: CGFloat = 340
    nonisolated static let inspectorMinimum: CGFloat = 280

    nonisolated static func fits(width: CGFloat) -> Bool {
        width >= sidebarMinimum + detailMinimum + inspectorMinimum + 2
    }

    enum Change {
        case capacity(Bool)
        case sidebar(Bool)
        case inspector
    }

    private var bothFit = false
    private var prefersInspector = true
    private var restoresSidebar = false

    func showsInspector(requested: Bool, sidebarOpen: Bool) -> Bool {
        requested && (bothFit || !sidebarOpen)
    }

    mutating func update(_ change: Change, drawer: DrawerPresentation, inspectorRequested: Bool) {
        var wantsSidebar = drawer.isOpen || restoresSidebar
        switch change {
        case .capacity(let fits):
            bothFit = fits
        case .sidebar(let open):
            wantsSidebar = open
            if open { prefersInspector = false }
        case .inspector:
            if inspectorRequested { prefersInspector = true }
        }
        restoresSidebar = wantsSidebar && inspectorRequested && !bothFit && prefersInspector
        let visible = wantsSidebar && !restoresSidebar
        if drawer.isOpen != visible { drawer.isOpen = visible }
    }
}
#endif

struct ChatSidebarContainer<Detail: View, Sidebar: View>: View {
    let isPersistent: Bool
    let presentation: DrawerPresentation
    let setSidebarOpen: (Bool) -> Void
    @ViewBuilder let detail: Detail
    @ViewBuilder let sidebar: Sidebar

    @Environment(\.interfaceScale) private var scale
    #if os(macOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    var body: some View {
        #if os(iOS)
        if isPersistent {
            splitView
        } else {
            NavigationStack {
                ConversationDrawer(presentation: presentation) {
                    detail
                } sidebar: {
                    sidebar
                }
            }
        }
        #else
        splitView
            .animation(reduceMotion ? nil : AppControlMotion.move, value: presentation.isOpen)
        #endif
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: columnVisibility) {
            sidebar
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: ChatColumnFit.sidebarMinimum, ideal: min(360, 300 * scale), max: 420)
                #else
                .navigationSplitViewColumnWidth(min: 260 * scale, ideal: 300 * scale, max: 380 * scale)
                #endif
        } detail: {
            NavigationStack {
                detail
                    #if os(macOS)
                    .frame(minWidth: ChatColumnFit.detailMinimum)
                    #endif
            }
        }
    }

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { presentation.isOpen ? .all : .detailOnly },
            set: { setSidebarOpen($0 != .detailOnly) }
        )
    }
}
