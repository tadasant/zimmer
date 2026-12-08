import SwiftUI
import UIKit
import UserNotifications
import ZimmerKit

/// The app: SwiftUI screens over ZimmerKit. The screens hold no sign-in rules and no
/// networking; `AppEnvironment` chooses the adapters and `AppModel` holds what is shown.
@main
struct ZimmerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// A main-actor class, so a Sendable reference that `window()` can read without the main actor.
    private let workspaces = Workspaces.shared

    init() {
        Theme.applyBarAppearance()
    }

    var body: some Scene {
        // A nonisolated function, not a closure literal. SwiftUI's AsyncRenderer thread can call a
        // WindowGroup's content off the main thread, and a closure written here is main-actor
        // isolated, so Swift 6 puts an executor check at its entry that traps (EXC_BREAKPOINT)
        // when it runs there. `window()` has no isolation and so no check, whatever isolation the
        // SDK gives the parameter; it only builds a view from a Sendable reference.
        WindowGroup(content: window)
    }

    private nonisolated func window() -> WorkspaceWindow {
        WorkspaceWindow(workspaces: workspaces)
    }
}

/// The window's content: the active deployment's screens, and the switcher over them.
///
/// Two views, because the outer one is built by the nonisolated `ZimmerApp.window()`: its init is
/// nonisolated too, so it can only hold a plain reference. `@ObservedObject` is main-actor
/// isolated, so the observing happens in `ObservedWorkspaceWindow`, built from this body.
private struct WorkspaceWindow: View {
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
            // `zimmer://` links from other apps (`CFBundleURLTypes` in Info.plist), and universal
            // links: a tapped https link to a page the deployment's apple-app-site-association
            // claims, on the host the associated-domains entitlement names. SwiftUI delivers both
            // here, the second as the https URL itself; `ExternalLink` reads either.
            .onOpenURL { url in
                Task { await workspaces.openFromElsewhere(url) }
            }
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
