#if os(macOS)
import AppKit
import SwiftUI

@main
enum RemoteCoderMacMain {
    @MainActor static func main() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-hosting-tests") {
            NSApplication.shared.setActivationPolicy(.accessory)
            NSApplication.shared.run()
            return
        }
        #endif
        RemoteCoderMacApp.main()
    }
}

struct RemoteCoderMacApp: App {
    @NSApplicationDelegateAdaptor(RemoteCoderMacAppDelegate.self) private var delegate
    private var app: RemoteCoderAppModel { delegate.app }

    var body: some Scene {
        Window("RemoteCoder", id: "main") {
            WindowRoot(app: app, environment: environment)
        }
        .defaultSize(width: 1100, height: 760)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            ToolbarCommands()
            ChatCommands(shortcuts: delegate.shortcuts)
            InterfaceZoomCommands(zoom: delegate.zoom)
        }

        Settings {
            SettingsView(workspace: app.workspace)
                .modifier(environment)
                .modifier(WindowOpeners(events: app.workspace.events))
        }
    }

    private var environment: AppEnvironment {
        AppEnvironment(app: app, theme: app.theme, zoom: delegate.zoom, quickEntry: delegate.quickEntry, shortcuts: delegate.shortcuts)
    }
}

private struct AppEnvironment: ViewModifier {
    let app: RemoteCoderAppModel
    let theme: AppThemeStore
    let zoom: InterfaceZoom
    let quickEntry: QuickEntry
    let shortcuts: ChatKeyboardShortcuts

    func body(content: Content) -> some View {
        content
            .disabled(app.workspace.isQuiescing)
            .defaultAppStorage(AppStorageScope.current.defaults)
            .environment(app.workspace.settings)
            .environment(app.workspace.modelPickerPreferences)
            .environment(theme)
            .environment(\.transcriptSurfaceRetention, app.workspace.retainedTranscripts)
            .environment(quickEntry)
            .environment(\.chatKeyboardShortcuts, shortcuts)
            .environment(\.appEnergyPolicy, app.energy.policy)
            .environment(\.siteIcons, app.workspace.siteIcons)
            .modifier(InterfaceZoomEnvironment(zoom: zoom))
    }
}

private struct WindowRoot: View {
    let app: RemoteCoderAppModel
    let environment: AppEnvironment

    var body: some View {
        Group {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-html-visual-fixture") {
                HTMLVisualFixture()
            } else {
                ChatRootView(workspace: app.workspace)
            }
            #else
            ChatRootView(workspace: app.workspace)
            #endif
        }
            .modifier(environment)
            .modifier(SceneLifecycle(app: app))
            .frame(minWidth: 720, minHeight: 520)
            .modifier(WindowOpeners(events: app.workspace.events))
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
    }
}

private struct WindowOpeners: ViewModifier {
    let events: ExternalEventRouter
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            events.attach(openMainWindow: { openWindow(id: "main") })
        }
    }
}

private struct SceneLifecycle: ViewModifier {
    let app: RemoteCoderAppModel
    @State private var sceneID = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { Task { await app.apply(.active, scene: sceneID) } }
            .onDisappear { Task { await app.detach(scene: sceneID) } }
    }
}
#endif
