import SwiftUI
import UIKit

struct TranscriptPager<Content: View>: UIViewControllerRepresentable {
    let conversation: ConversationAddress?
    let visit: TranscriptReadingPosition
    let items: [ChatStreamItem]
    let renderedMessages: RenderedMessageStore
    let content: (Binding<CGFloat>) -> Content

    func makeUIViewController(context: Context) -> TranscriptPagerController<Content> { TranscriptPagerController() }

    func updateUIViewController(_ pager: TranscriptPagerController<Content>, context: Context) {
        pager.show(self, transaction: context.transaction)
    }
}

final class TranscriptPagerController<Content: View>: UIViewController {
    private var pages: [TranscriptPage<Content>] = []

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        pages.removeLast(max(0, pages.count - 1))
    }

    func show(_ next: TranscriptPager<Content>, transaction: Transaction) {
        let current = pages.first
        if let current, current.visit === next.visit {
            withTransaction(transaction) { current.update(to: next) }
            return
        }
        let kept = pages.firstIndex { $0.shows(next) }.map { pages.remove(at: $0) }
        let page = kept ?? TranscriptPage(showing: next, bottomBarHeight: current?.bottomBarHeight ?? 0)
        if let kept {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { kept.beginVisit(to: next) }
        }
        pages.insert(page, at: 0)
        if let current, current !== page {
            remove(current.host)
            if !current.isReturnable { pages.remove(at: 1) }
        }
        pages.removeLast(max(0, pages.count - 1 - TranscriptPagerLimits.keptPages))
        if page.host.parent == nil { embed(page.host) }
    }

    private func remove(_ host: UIViewController) {
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }

    private func embed(_ host: UIViewController) {
        addChild(host)
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private enum TranscriptPagerLimits {
    static var keptPages: Int {
        #if RC_PERF_HARNESS
        if let kept = PerfBuild.keptChats { return kept }
        #endif
        return 5
    }
}

@MainActor
private final class TranscriptPage<Content: View> {
    private(set) var visit: TranscriptReadingPosition
    private var conversation: ConversationAddress?
    private let renderedMessages: RenderedMessageStore
    private let position = TranscriptPosition()
    private let inputs: TranscriptPageInputs<Content>
    let host: UIHostingController<TranscriptPageRoot<Content>>

    var isReturnable: Bool { conversation != nil }
    var bottomBarHeight: CGFloat { inputs.bottomBarHeight }

    init(showing pager: TranscriptPager<Content>, bottomBarHeight: CGFloat) {
        visit = pager.visit
        conversation = pager.conversation
        renderedMessages = pager.renderedMessages
        inputs = TranscriptPageInputs(content: pager.content, bottomBarHeight: bottomBarHeight)
        host = UIHostingController(rootView: TranscriptPageRoot(inputs: inputs, position: position))
    }

    func shows(_ pager: TranscriptPager<Content>) -> Bool {
        isReturnable && conversation == pager.conversation && renderedMessages === pager.renderedMessages
    }

    func update(to pager: TranscriptPager<Content>) {
        conversation = pager.conversation
        inputs.content = pager.content
    }

    func beginVisit(to pager: TranscriptPager<Content>) {
        visit = pager.visit
        position.beginVisit(showing: pager.items)
        inputs.content = pager.content
    }
}

@MainActor
@Observable
private final class TranscriptPageInputs<Content: View> {
    var content: (Binding<CGFloat>) -> Content
    var bottomBarHeight: CGFloat

    init(content: @escaping (Binding<CGFloat>) -> Content, bottomBarHeight: CGFloat) {
        self.content = content
        self.bottomBarHeight = bottomBarHeight
    }
}

private struct TranscriptPageRoot<Content: View>: View {
    @Bindable var inputs: TranscriptPageInputs<Content>
    let position: TranscriptPosition

    var body: some View {
        inputs.content($inputs.bottomBarHeight).environment(position)
    }
}
