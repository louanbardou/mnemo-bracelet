import UserNotifications

/// Quand l'app n'est pas à l'écran, une notification locale rappelle que l'enregistrement est actif.
/// Notification strictement locale : aucun service de notification distant.
enum RecordingNotifier {
    private static let identifier = "recording-active"

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func isDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    static func show(_ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "🔴 Enregistrement du bracelet actif"
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    static func showFailure(_ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Enregistrement arrêté"
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "recording-failed", content: content, trigger: nil))
    }

    static func clear() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
    }
}
