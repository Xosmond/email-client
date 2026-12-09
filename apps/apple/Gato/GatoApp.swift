import GatoKit
import SwiftUI
import UserNotifications

@main
struct GatoApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #else
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(Palette.accent)
                .onOpenURL { url in
                    // gato://pair?url=…&psk=… (QR or pasted link). gato://oauth/… is consumed
                    // by ASWebAuthenticationSession and never reaches here.
                    if url.host == "pair" {
                        model.pendingPairLink = url.absoluteString
                        model.path = [.mailbox(.inbox, accountID: nil)]
                        model.show(.relay)
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active: model.didBecomeActive()
                    case .background: model.didEnterBackground()
                    default: break
                    }
                }
                .task { openDebugMessageIfRequested() }
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        #endif

        #if os(macOS)
        Settings {
            MacSettingsView().environment(model)
        }
        #endif
    }

    /// `-GatoOpenSubject "Revisión del contrato Q1"`: opens that message at launch
    /// (used to take reader screenshots in the simulator with sample data).
    @MainActor
    private func openDebugMessageIfRequested() {
        // `-GatoScreen buzones|relay|todo|agregar|redactor`: screenshot helpers for sample mode.
        switch UserDefaults.standard.string(forKey: "GatoScreen") {
        case "buzones": model.path = []
        case "relay": model.path = [.mailbox(.inbox, accountID: nil), .relay]
        case "todo": model.filter = .all
        case "agregar": model.showAddAccount = true
        case "redactor":
            if let s = model.summaries(.inbox, accountID: nil, filter: .all).first(where: { $0.message.subject == "Revisión del contrato Q1" }) {
                model.reply(to: s)
            }
        default: break
        }
        guard let subject = UserDefaults.standard.string(forKey: "GatoOpenSubject"), !subject.isEmpty,
              let match = model.summaries(.inbox, accountID: nil, filter: .all).first(where: { $0.message.subject == subject })
        else { return }
        model.path = [.mailbox(.inbox, accountID: nil), .message(match.id, folderPath: match.folderPath)]
    }
}

/// Push registration and notification taps.
final class AppDelegate: NSObject, UNUserNotificationCenterDelegate {
    @MainActor
    func setUpNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Sample mode never registers with the relay; don't prompt for permission there.
        guard !AppModel.shared.isSample else { return }
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        // .badge: the relay's number also applies while Gato is open (badge-only pushes too).
        [.banner, .list, .sound, .badge]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        // The relay's test notification carries no acct/uid: nothing to open.
        guard let route = NotificationRoute(userInfo: content.userInfo) else { return }
        let isSummary = NotificationRoute.isSummaryAlert(title: content.title)
        await AppModel.shared.open(route, isSummary: isSummary)
    }
}

#if os(iOS)
import UIKit

extension AppDelegate: UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        setUpNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppModel.shared.didRegisterForRemoteNotifications(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        // Expected in the simulator and in unsigned builds (no aps-environment entitlement).
    }
}
#else
import AppKit

extension AppDelegate: NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpNotifications()
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppModel.shared.didRegisterForRemoteNotifications(token: deviceToken)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {}
}
#endif
