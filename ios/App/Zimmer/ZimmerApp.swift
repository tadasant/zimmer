import SwiftUI
import UIKit
import UserNotifications
import ZimmerKit

/// The app: SwiftUI screens over ZimmerKit. The screens hold no sign-in rules and no
/// networking; `AppEnvironment` chooses the adapters and `AppModel` holds what is shown.
@main
struct ZimmerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Theme.applyBarAppearance()
    }

    var body: some Scene {
        let workspaces = Workspaces.shared
        // `@Sendable`, so the closure is not main-actor isolated and Swift 6 emits no executor
        // check at its entry. On iOS 27 SwiftUI's AsyncRenderer thread sometimes calls a
        // WindowGroup's content closure, as it did mid-switch while the switcher sheet animated
        // away, and the check trapped the app (EXC_BREAKPOINT in `closure #1 in
        // ZimmerApp.body.getter`). The closure only builds a view from a Sendable reference; every
        // read of `Workspaces` happens in `WorkspaceWindow.body`, which SwiftUI calls on the main
        // actor.
        WindowGroup { @Sendable in
            WorkspaceWindow(workspaces: workspaces)
        }
    }
}

/// The window's content: the active deployment's screens, and the switcher over them.
private struct WorkspaceWindow: View {
    /// A main-actor class, so a Sendable reference the WindowGroup closure can hand over without
    /// touching it. It is observed one level down, in a view this body builds on the main actor.
    let workspaces: Workspaces

    nonisolated init(workspaces: Workspaces) {
        self.workspaces = workspaces
    }

    var body: some View {
        ObservedWorkspaceWindow(workspaces: workspaces)
    }
}

private struct ObservedWorkspaceWindow: View {
    @ObservedObject var workspaces: Workspaces

    var body: some View {
        // Keyed on the active deployment's model: a switch is a new tree, so no screen's state
        // — a scroll position, a sheet, a half-typed search — survives into the other one.
        RootView()
            .environmentObject(workspaces.model)
            .environmentObject(workspaces)
            .id(ObjectIdentifier(workspaces.model))
            // Outside the keyed tree, so a switch or a removal that rebuilds it does not take
            // the switcher down and have to raise it again mid-dismissal.
            .sheet(isPresented: $workspaces.showingSwitcher) {
                DeploymentSwitcher()
                    .environmentObject(workspaces.model)
                    .environmentObject(workspaces)
            }
            .tint(Theme.accent)
            .task(id: ObjectIdentifier(workspaces.model)) {
                let model = workspaces.model
                PushCoordinator.shared.model = model
                await model.start()
            }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // A call the last run died in gets its end logged now, not whenever the next call starts.
        _ = LiveTelemetry.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushCoordinator.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushCoordinator.shared.didFailToRegister(error)
    }

    /// Shown even while the app is open: a session asking for input is worth the banner.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let payload = PushPayload(userInfo: response.notification.request.content.userInfo)
        await MainActor.run { PushCoordinator.shared.open(payload) }
    }
}
