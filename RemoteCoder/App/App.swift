import AppIntents
import OSLog
import SwiftUI
import UIKit
import UserNotifications

final class RemoteCoderAppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let app = RemoteCoderAppModel.live()
    private static let logger = AppLogger(category: "AppDelegate")

    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AppDependencyManager.shared.add(dependency: self.app.workspace)
        AppDependencyManager.shared.add(dependency: self.app.voiceCalls as any VoiceCallControls)
        return true
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        VoiceModeDiagnostics.log("app delegate launch started")
        #if DEBUG
        if SyntheticDictationProbe.Request(arguments: ProcessInfo.processInfo.arguments) != nil { return true }
        #endif
        app.start()
        UNUserNotificationCenter.current().delegate = self

        VoiceModeDiagnostics.log("app delegate launch completed")
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let payloadJSON = options.notificationResponse.flatMap(Self.completionTapPayload) {
            app.handleNotificationTap(payloadJSON: payloadJSON)
        }
        return UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    }

    private static func completionTapPayload(of response: UNNotificationResponse) -> String? {
        let payload = response.notification.request.content.userInfo[TaskCompletionNotificationConstants.userInfoPayloadKey]
        // Preserve an unreadable tap through cold launch too, without storing
        // arbitrary payload contents or inventing a conversation identity.
        return payload.map { $0 as? String ?? "null" }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.count == 1, let press = presses.first, !(press.responder is any UIKeyInput),
              let window = press.window, ChatNavigationKeys.handle(press, in: window) else {
            super.pressesBegan(presses, with: event)
            return
        }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        app.terminate()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let content = notification.request.content
        Task { @MainActor in
            completionHandler(await Self.foregroundNotificationOptions(
                userInfo: content.userInfo, title: content.title, body: content.body,
                applicationIsActive: { [app] in app.isApplicationActive },
                workspace: app.workspace
            ))
        }
    }

    /// The delegate's presentation boundary, injectable for lifecycle regression
    /// tests without registering a device or building the app model.
    static func foregroundNotificationOptions(
        userInfo: [AnyHashable: Any], title: String = "", body: String = "",
        applicationIsActive: @MainActor () -> Bool,
        workspace: ChatWorkspaceModel
    ) async -> UNNotificationPresentationOptions {
        let delivery = await ForegroundNotificationPresentation.prepare(
            payloadJSON: userInfo[TaskCompletionNotificationConstants.userInfoPayloadKey] as? String,
            title: title, body: body,
            containsPayload: userInfo[TaskCompletionNotificationConstants.userInfoPayloadKey] != nil
        )
        if let field = delivery.decodingFailure {
            Self.logger.error("notification payload unreadable field=\(field)")
        }
        // Re-read UIKit after decoding: an inactive callback uses the system
        // surface; it must never consume a banner invisible during the transition.
        switch workspace.receiveNotification(delivery, applicationIsActive: applicationIsActive()) {
        case .system: return [.banner, .list, .sound]
        case .suppressed: return []
        case .inApp:
            // Explicit spoken notifications retain their requested audio without
            // adding a second visual surface above the in-app banner.
            return userInfo[RemoteCoderNotificationAudioKeys.url] is String
                && userInfo[RemoteCoderNotificationAudioKeys.filename] is String ? [.sound] : []
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard let payloadJSON = Self.completionTapPayload(of: response) else {
            completionHandler()
            return
        }

        Task { @MainActor in
            app.handleNotificationTap(payloadJSON: payloadJSON)
            Self.logger.notice("Received task completion notification tap.")
            completionHandler()
        }
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            app.workspace.pushTokens.receiveAPNs(deviceToken)
        }
        Self.logger.info("Registered for remote notifications.")
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Self.logger.error("Failed to register for remote notifications: \(error.localizedDescription)")
    }
}

@main
struct RemoteCoderApp: App {
    @UIApplicationDelegateAdaptor(RemoteCoderAppDelegate.self) private var appDelegate

    init() {
        VoiceModeDiagnostics.log("app init")
    }

    var body: some Scene {
        WindowGroup {
            WindowRoot(app: appDelegate.app)
        }
    }
}

private struct WindowRoot: View {
    let app: RemoteCoderAppModel

    var body: some View {
        #if DEBUG
        if let request = SyntheticDictationProbe.Request(arguments: ProcessInfo.processInfo.arguments) {
            SyntheticDictationProbeView(request: request)
        } else {
            root
        }
        #else
        root
        #endif
    }

    private var root: some View {
        Group {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-html-visual-fixture") {
                HTMLVisualFixture()
            } else if ProcessInfo.processInfo.arguments.contains("-mermaid-preview-fixture") {
                MermaidPreviewFixture()
            } else if let state = PreviewVisualRows.Mode.launchState {
                ChatScreenPreview(pills: .none) { PreviewVisualRows(state) }
            } else {
                ChatRootView(workspace: app.workspace)
            }
            #else
            ChatRootView(workspace: app.workspace)
            #endif
        }
        .environment(app.workspace.settings)
        .environment(app.workspace.modelPickerPreferences)
        .environment(app.theme)
        .environment(app.liveNavigationSetup)
        .environment(\.appEnergyPolicy, app.energy.policy)
        .environment(\.siteIcons, app.workspace.siteIcons)
        .modifier(SceneLifecycle(app: app))
        .background { HapticAttachment(voiceCall: app.voiceCalls.call) }
    }
}

#if DEBUG
private struct SyntheticDictationProbeView: View {
    let request: SyntheticDictationProbe.Request
    @State private var receipt: SyntheticDictationProbe.Receipt?

    var body: some View {
        Text(receipt.map { "\($0.status.rawValue) \($0.captureID?.uuidString ?? "")" } ?? "running")
            .accessibilityIdentifier("synthetic-dictation-status")
            .task { receipt = await SyntheticDictationProbe.launch(request, background: UIKitBackgroundExecution()) }
    }
}
#endif

private struct SceneLifecycle: ViewModifier {
    let app: RemoteCoderAppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var sceneID = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                Task { await app.apply(phase, scene: sceneID) }
            }
            .onDisappear {
                Task { await app.detach(scene: sceneID) }
            }
    }
}
