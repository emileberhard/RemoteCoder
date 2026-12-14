import SwiftUI

@Observable @MainActor
final class DrawerActionMenu {
    let rows = ScrollItemContextMenu<ConversationAddress>()
    private(set) var session: Session?
    @ObservationIgnored var viewport = CGRect.zero
    @ObservationIgnored var rowHeight: CGFloat = 44

    @Observable @MainActor
    final class Session: Identifiable {
        let id = UUID()
        let content: ScrollItemMenuContent<ConversationAddress>
        let origin: CGPoint
        let actions: CGRect
        let rowHeight: CGFloat
        let previewAbove: Bool
        private(set) var hovered: Int?
        @ObservationIgnored private var slid = false

        init(_ content: ScrollItemMenuContent<ConversationAddress>, origin: CGPoint, viewport: CGRect, rowHeight: CGFloat) {
            self.content = content
            self.origin = origin
            self.rowHeight = rowHeight
            previewAbove = origin.y < viewport.midY
            let width = min(viewport.width, max(260, 6 * rowHeight))
            let height = min(viewport.height, CGFloat(content.items.count) * rowHeight + 12)
            let x = min(max(viewport.minX, origin.x - width / 2), viewport.maxX - width)
            let preview = min(170, viewport.height - height)
            let y = previewAbove
                ? min(max(origin.y + 24, viewport.minY + preview), viewport.maxY - height)
                : max(min(origin.y - 24 - height, viewport.maxY - preview - height), viewport.minY)
            actions = CGRect(x: x, y: y, width: width, height: height)
        }

        func target(at point: CGPoint) -> Int? {
            guard actions.insetBy(dx: 6, dy: 6).contains(point) else { return nil }
            let index = Int((point.y - actions.minY - 6) / rowHeight)
            return content.items.indices.contains(index) ? index : nil
        }

        func hasSlid(to point: CGPoint) -> Bool {
            slid || hypot(point.x - origin.x, point.y - origin.y) > 8
        }

        func move(to point: CGPoint) {
            guard hasSlid(to: point) else { return }
            slid = true
            let next = target(at: point)
            guard next != hovered else { return }
            hovered = next
            if next != nil { HapticService.shared.playInteraction(.selection, owner: id) }
        }
    }

    func present(_ content: ScrollItemMenuContent<ConversationAddress>, at point: CGPoint) -> Session? {
        guard !viewport.isEmpty, session == nil else { return nil }
        let session = Session(content, origin: point, viewport: viewport, rowHeight: rowHeight)
        self.session = session
        HapticService.shared.beginInteraction(owner: session.id)
        HapticService.shared.playInteraction(.lift, owner: session.id)
        return session
    }

    func release(_ session: Session, at point: CGPoint) {
        guard self.session === session else { return }
        guard session.hasSlid(to: point) else {
            HapticService.shared.finishInteraction(owner: session.id)
            return
        }
        guard let index = session.target(at: point) else { dismiss(); return }
        choose(session, index: index)
    }

    func choose(_ session: Session, index: Int) {
        guard self.session === session else { return }
        self.session = nil
        HapticService.shared.finishInteraction(owner: session.id)
        session.content.items[index].perform()
    }

    func dismiss() {
        guard let session else { return }
        self.session = nil
        HapticService.shared.cancelInteraction(owner: session.id)
    }
}

struct DrawerActionMenuHost: ViewModifier {
    let presentation: DrawerPresentation
    @State private var menu = DrawerActionMenu()
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .environment(menu)
            .overlay {
                GeometryReader { geometry in
                    if let session = menu.session {
                        DrawerActionPanel(menu: menu, session: session, frame: geometry.frame(in: .global))
                            .id(session.id)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: reduceMotion ? 0.08 : 0.14), value: menu.session?.id)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    menu.dismiss()
                    menu.viewport = frame.insetBy(dx: 12, dy: 8)
                }
            }
            .onChange(of: rowHeight, initial: true) {
                menu.dismiss()
                menu.rowHeight = max(44, rowHeight)
            }
            .onChange(of: scenePhase) { if scenePhase != .active { menu.dismiss() } }
            .onChange(of: presentation.isOpen) { if !presentation.isOpen { menu.dismiss() } }
            .onDisappear { menu.dismiss() }
    }
}

private struct DrawerActionPanel: View {
    let menu: DrawerActionMenu
    let session: DrawerActionMenu.Session
    let frame: CGRect

    var body: some View {
        let rect = session.actions
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        let space = session.previewAbove ? rect.minY - frame.minY : frame.maxY - rect.maxY
        ZStack {
            Color.black.opacity(0.26)
                .ignoresSafeArea()
                .onTapGesture { menu.dismiss() }
            if space >= 120 {
                let height = min(space - 20, 320)
                let edge = min(172, frame.width / 2)
                let x = max(frame.minX + edge, min(rect.midX, frame.maxX - edge))
                let y = session.previewAbove ? rect.minY - 10 - height / 2 : rect.maxY + 10 + height / 2
                session.content.preview
                    .frame(maxHeight: height, alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
                    .clipShape(shape)
                    .themedSurface(cornerRadius: 26)
                    .frame(height: height, alignment: session.previewAbove ? .bottom : .top)
                    .position(x: x - frame.minX, y: y - frame.minY)
                    .allowsHitTesting(false)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(session.content.items.enumerated(), id: \.element.id) { index, item in
                        Button { menu.choose(session, index: index) } label: {
                            Label(item.title, systemImage: item.systemImage)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: session.rowHeight)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .background(session.hovered == index ? Color.primary.opacity(0.15) : .clear, in: .rect(cornerRadius: 20))
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(6)
            .frame(width: rect.width, height: rect.height)
            .clipShape(shape)
            .appGlass(in: shape)
            .position(x: rect.midX - frame.minX, y: rect.midY - frame.minY)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { menu.dismiss() }
    }
}
