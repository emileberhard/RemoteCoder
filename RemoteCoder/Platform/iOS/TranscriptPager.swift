import SwiftUI
import UIKit

struct TranscriptPager<Content: View>: View {
    let conversation: ConversationAddress?
    let visit: TranscriptReadingPosition
    let items: [ChatStreamItem]
    let renderedMessages: RenderedMessageStore
    let content: TranscriptPageContent<Content>

    @Environment(\.transcriptCrossfade) private var crossfade

    var body: some View {
        GeometryReader { proxy in
            TranscriptPages(pager: self, insets: proxy.safeAreaInsets, crossfade: crossfade).ignoresSafeArea()
        }
    }
}

@MainActor
final class TranscriptPageContent<Content: View> {
    let build: () -> Content

    init(_ build: @escaping () -> Content) { self.build = build }
}

private struct TranscriptPages<Content: View>: UIViewControllerRepresentable {
    let pager: TranscriptPager<Content>
    let insets: EdgeInsets
    let crossfade: TranscriptCrossfade?

    func makeUIViewController(context: Context) -> TranscriptPagesController<Content> {
        TranscriptPagesController<Content>(crossfade: crossfade)
    }

    func updateUIViewController(_ pages: TranscriptPagesController<Content>, context: Context) {
        pages.show(pager, insets: insets, transaction: context.transaction)
    }
}

private final class TranscriptPagesController<Content: View>: UIViewController, TranscriptPageTurning {
    private var pages: [TranscriptPage<Content>] = []
    private var turnedFrom: TranscriptPage<Content>?
    private weak var crossfade: TranscriptCrossfade?

    init(crossfade: TranscriptCrossfade?) {
        self.crossfade = crossfade
        super.init(nibName: nil, bundle: nil)
        crossfade?.pages = self
    }

    required init?(coder: NSCoder) { nil }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        releaseKeptPages()
    }

    func show(_ next: TranscriptPager<Content>, insets: EdgeInsets, transaction: Transaction) {
        if let shown = turnedFrom ?? pages.first, shown.visit === next.visit {
            withTransaction(transaction) { shown.update(to: next, insets: insets) }
            return
        }
        let turned = turnedFrom != nil
        turnedFrom = nil
        let current = pages.first
        let kept = pages.firstIndex { $0.shows(next) }.map { pages.remove(at: $0) }
        let page = kept ?? TranscriptPage(showing: next, insets: insets)
        if let kept {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { kept.beginVisit(to: next, insets: insets) }
        }
        pages.insert(page, at: 0)
        if let current {
            if current !== page { fadeOut(current) } else if !turned { crossfade?.stay() }
        }
        pages.removeAll { $0 !== page && !$0.isReturnable }
        pages.removeLast(max(0, pages.count - 1 - TranscriptPagerLimits.keptPages))
        if !page.isShown { embed(page) }
    }

    func releaseKeptPages() {
        let shown = pages.first
        pages.removeAll { $0 !== shown && $0 !== turnedFrom }
    }

    func turn(to destination: TranscriptCrossfade.Destination) -> Bool {
        guard turnedFrom == nil, let leaving = pages.first,
              let index = pages.firstIndex(where: { $0.isReady(for: destination) }), index > 0 else { return false }
        let page = pages.remove(at: index)
        pages.insert(page, at: 0)
        turnedFrom = leaving
        page.takeInsets(of: leaving)
        fadeOut(leaving)
        embed(page)
        return true
    }

    func turnBack() {
        guard let leaving = turnedFrom, let index = pages.firstIndex(where: { $0 === leaving }), let page = pages.first else { return }
        turnedFrom = nil
        pages.remove(at: index)
        pages.insert(leaving, at: 0)
        remove(page)
        embed(leaving)
    }

    private func fadeOut(_ page: TranscriptPage<Content>) {
        let copy = page.messagesCopy(in: view)
        remove(page)
        guard let copy else { return }
        view.insertSubview(copy, at: 0)
        crossfade?.leaves(copy)
    }

    private func remove(_ page: TranscriptPage<Content>) {
        page.isShown = false
        page.host.view.isHidden = true
        Task { detach(page) }
    }

    private func detach(_ page: TranscriptPage<Content>) {
        guard !page.isShown, page.host.parent != nil else { return }
        page.settle()
        page.host.willMove(toParent: nil)
        page.host.view.removeFromSuperview()
        page.host.removeFromParent()
        page.host.view.isHidden = false
    }

    private func embed(_ page: TranscriptPage<Content>) {
        detach(page)
        page.isShown = true
        let host = page.host
        addChild(host)
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private enum TranscriptPagerLimits {
    static let keptPages = 5
}

@MainActor
private final class TranscriptPage<Content: View> {
    private(set) var visit: TranscriptReadingPosition
    private var conversation: ConversationAddress?
    private var items: [ChatStreamItem]
    private let renderedMessages: RenderedMessageStore
    private let position = TranscriptPosition()
    private let inputs: TranscriptPageInputs<Content>
    let host: UIHostingController<TranscriptPageRoot<Content>>

    var isReturnable: Bool { conversation != nil && !renderedMessages.isRetired }

    init(showing pager: TranscriptPager<Content>, insets: EdgeInsets) {
        visit = pager.visit
        conversation = pager.conversation
        items = pager.items
        renderedMessages = pager.renderedMessages
        inputs = TranscriptPageInputs(content: pager.content, insets: insets)
        host = UIHostingController(rootView: TranscriptPageRoot(inputs: inputs, position: position))
        host.safeAreaRegions = []
        isShown = false
    }

    func isReady(for destination: TranscriptCrossfade.Destination) -> Bool {
        isReturnable && conversation == destination.conversation && position.restsAtLatest && !items.isEmpty
            && destination.items.differsOnlyInStreamingText(from: items)
    }

    var isShown: Bool {
        get { position.visibility.isAttached }
        set { position.visibility.isAttached = newValue }
    }

    func settle() {
        for _ in 0..<2 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }
    }

    func takeInsets(of page: TranscriptPage) { inputs.show(inputs.content, insets: page.inputs.insets) }

    func messagesCopy(in view: UIView) -> UIView? {
        guard let messages = position.interaction.scrollView, let copy = messages.snapshotView(afterScreenUpdates: false) else { return nil }
        copy.frame = messages.convert(messages.bounds, to: view)
        copy.layer.mask = headerShade(over: copy.bounds)
        return copy
    }

    private func headerShade(over bounds: CGRect) -> CALayer {
        let shade = CAGradientLayer()
        shade.frame = bounds
        let header = inputs.insets.top + 28
        let dimmed = UIColor.black.withAlphaComponent(0.5).cgColor
        shade.colors = [dimmed, dimmed, UIColor.black.cgColor]
        shade.locations = [0, header, header + 12].map { NSNumber(value: $0 / bounds.height) }
        return shade
    }

    func shows(_ pager: TranscriptPager<Content>) -> Bool {
        isReturnable && conversation == pager.conversation && renderedMessages === pager.renderedMessages
    }

    func update(to pager: TranscriptPager<Content>, insets: EdgeInsets) {
        conversation = pager.conversation
        items = pager.items
        inputs.show(pager.content, insets: insets)
    }

    func beginVisit(to pager: TranscriptPager<Content>, insets: EdgeInsets) {
        visit = pager.visit
        items = pager.items
        position.beginVisit(showing: pager.items)
        inputs.show(pager.content, insets: insets)
    }
}

@MainActor
@Observable
private final class TranscriptPageInputs<Content: View> {
    private(set) var content: TranscriptPageContent<Content>
    private(set) var insets: EdgeInsets

    init(content: TranscriptPageContent<Content>, insets: EdgeInsets) {
        self.content = content
        self.insets = insets
    }

    func show(_ content: TranscriptPageContent<Content>, insets: EdgeInsets) {
        if self.content !== content { self.content = content }
        if self.insets != insets { self.insets = insets }
    }
}

private struct TranscriptPageRoot<Content: View>: View {
    let inputs: TranscriptPageInputs<Content>
    let position: TranscriptPosition

    var body: some View {
        TranscriptPageBody(content: inputs.content)
            .safeAreaPadding(inputs.insets)
            .environment(position)
    }
}

private struct TranscriptPageBody<Content: View>: View {
    let content: TranscriptPageContent<Content>

    var body: some View { content.build() }
}
