import SwiftUI
import UIKit

@MainActor
final class TranscriptRowHost {
    private let controller: UIHostingController<AnyView>
    private var width: CGFloat = 0
    private var height: CGFloat?
    private(set) var isPlaced = false
    var onHeightChange: (CGFloat) -> Void = { _ in }

    var view: UIView { controller.view }

    init(in rowsView: UIView, parent: UIViewController?) {
        controller = UIHostingController(rootView: AnyView(EmptyView()))
        controller.sizingOptions = []
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        controller.view.isHidden = true
        parent?.addChild(controller)
        rowsView.addSubview(controller.view)
        if let parent { controller.didMove(toParent: parent) }
        PerfBuild.count("rows.hostCreated")
    }

    func show(_ content: some View) {
        height = nil
        controller.rootView = AnyView(
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { [weak self] height in
                    self?.heightChanged(to: height)
                }
        )
    }

    func measure(width: CGFloat) -> CGFloat {
        if let height, self.width == width { return height }
        let span = PerfBuild.span("rows.measure"); defer { span.end() }
        let measured = controller.sizeThatFits(in: CGSize(width: width, height: UIView.layoutFittingExpandedSize.height)).height
        self.width = width
        height = measured
        return measured
    }

    func place(in frame: CGRect) {
        if view.frame != frame { view.frame = frame }
        guard !isPlaced else { return }
        isPlaced = true
        view.isHidden = false
    }

    func applyChanges() {
        for _ in 0..<2 {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    func remove() {
        onHeightChange = { _ in }
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        PerfBuild.count("rows.hostRemoved")
    }

    private func heightChanged(to next: CGFloat) {
        guard let height, abs(height - next) > 0.01, view.frame.width == width else { return }
        self.height = next
        onHeightChange(next)
    }
}
