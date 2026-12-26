import SwiftUI

struct ChatSidebarContainer<Detail: View, Sidebar: View>: View {
    let isPersistent: Bool
    let presentation: DrawerPresentation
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
                .navigationSplitViewColumnWidth(min: 240, ideal: min(360, 300 * scale), max: 420)
                #else
                .navigationSplitViewColumnWidth(min: 260 * scale, ideal: 300 * scale, max: 380 * scale)
                #endif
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
