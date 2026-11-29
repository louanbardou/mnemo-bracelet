import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private(set) var bracelet: BraceletManager!

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Créé dès le lancement (même en arrière-plan) pour la restauration d'état CoreBluetooth.
        bracelet = BraceletManager()
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    /// App à l'écran : seules les alertes de synchronisation s'affichent, les autres restent muettes comme avant.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        notification.request.identifier.hasPrefix(HealthMonitor.notificationPrefix) ? [.banner, .list, .sound] : []
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == Uploader.sessionIdentifier else { return completionHandler() }
        bracelet.uploader.backgroundCompletion = completionHandler
    }
}

@main
struct BraceletApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(delegate.bracelet)
                .environmentObject(delegate.bracelet.uploader)
                .environmentObject(delegate.bracelet.musicFilter)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: delegate.bracelet.appBecameActive()
            case .background:
                delegate.bracelet.appEnteredBackground()
                HealthMonitor.shared.scheduleBackgroundRefresh()
            default: break
            }
        }
        .backgroundTask(.appRefresh(HealthMonitor.taskIdentifier)) {
            await HealthMonitor.shared.scheduleBackgroundRefresh()  // la suivante d'abord
            await HealthMonitor.shared.refresh()
        }
    }
}
