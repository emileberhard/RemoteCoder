import SwiftUI
import UIKit

struct StreamingRevealCoverView: UIViewRepresentable {
    let covers: [StreamingRevealCover]

    func makeUIView(context: Context) -> StreamingRevealCoverHost {
        StreamingRevealCoverHost()
    }

    func updateUIView(_ view: StreamingRevealCoverHost, context: Context) {
        let hapticFrame: (@MainActor (TimeInterval) -> Void)?
        if let handle = context.environment.streamingHaptics {
            hapticFrame = { time in handle.frame(at: time) }
        } else {
            hapticFrame = nil
        }
        view.layers.update(covers, color: Color.appSystemBackground.resolve(in: context.environment).cgColor,
                           hapticFrame: hapticFrame)
    }

    static func dismantleUIView(_ view: StreamingRevealCoverHost, coordinator: ()) {
        view.layers.stop()
    }
}

final class StreamingRevealCoverHost: UIView {
    private(set) lazy var layers = StreamingRevealCoverLayers(host: layer) { CADisplayLink(target: $0, selector: $1) }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { layers.stop() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
