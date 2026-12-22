import SwiftUI

struct LateContent<Content: View>: View {
    let delay: Duration
    @ViewBuilder let content: Content
    @State private var isDue = false

    init(after delay: Duration = .milliseconds(500), @ViewBuilder content: () -> Content) {
        self.delay = delay
        self.content = content()
    }

    var body: some View {
        ZStack {
            if isDue { content.transition(.opacity) }
        }
        .task {
            do { try await Task.sleep(for: delay) } catch { return }
            withAnimation(AppControlMotion.move) { isDue = true }
        }
    }
}
