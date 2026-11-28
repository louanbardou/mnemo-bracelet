import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    private(set) var bracelet: BraceletManager!

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Créé dès le lancement (même en arrière-plan) pour la restauration d'état CoreBluetooth.
        bracelet = BraceletManager()
        return true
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
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: delegate.bracelet.appBecameActive()
            case .background: delegate.bracelet.appEnteredBackground()
            default: break
            }
        }
    }
}
