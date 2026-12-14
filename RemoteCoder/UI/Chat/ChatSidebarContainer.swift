import SwiftUI

struct ChatSidebarContainer<Detail: View, Sidebar: View>: View {
    let isPersistent: Bool
    let presentation: DrawerPresentation
    @ViewBuilder let detail: Detail
    @ViewBuilder let sidebar: Sidebar

    @Environment(\.interfaceScale) private var scale

    var body: some View {
        #if os(iOS)
        sidebarLayout.modifier(DrawerActionMenuHost(presentation: presentation))
        #else
        splitView
        #endif
    }

    #if os(iOS)
    @ViewBuilder private var sidebarLayout: some View {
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
    }
    #endif

    private var splitView: some View {
        NavigationSplitView(columnVisibility: columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 260 * scale, ideal: 300 * scale, max: 380 * scale)
        } detail: {
            NavigationStack {
                detail
                    #if os(macOS)
                    .frame(minWidth: 340)
                    #endif
            }
        }
    }

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { presentation.isOpen ? .all : .detailOnly },
            set: { presentation.isOpen = $0 != .detailOnly }
        )
    }
}
