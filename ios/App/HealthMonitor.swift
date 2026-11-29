import BackgroundTasks
import BraceletCore
import UIKit
import UserNotifications

/// Surveillance des synchronisations : lit l'état tenu par le serveur et prévient d'un problème nouveau.
/// App fermée, rien ne garantit une lecture : il n'y a pas de service de notifications distantes, et iOS choisit
/// seul quand (et si) il accorde le rafraîchissement en arrière-plan.
@MainActor
final class HealthMonitor: ObservableObject {
    static let shared = HealthMonitor()
    nonisolated static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "mnemo") + ".health"
    nonisolated static let notificationPrefix = "health-"
    /// À l'écran.
    static let visibleInterval: TimeInterval = 5 * 60
    /// Quand l'envoi d'un segment réveille l'app.
    private static let opportunisticInterval: TimeInterval = 15 * 60

    @Published private(set) var state: HealthState
    var problems: [HealthReport.Problem] { state.problems(at: Date()) }

    private static let stateKey = "healthState", logKey = "healthNotified"
    private var lastAttempt: Date?
    private var running: Task<Void, Never>?
    private let sample: Bool

    private init() {
        #if DEBUG
        if DebugOptions.sampleData {
            // Aucune requête ni notification avec les données d'exemple.
            sample = true
            var state = HealthState()
            state.succeeded(SampleHealth.report)
            self.state = state
            return
        }
        #endif
        sample = false
        state = Self.load(HealthState.self, Self.stateKey) ?? HealthState()
    }

    func refresh() async {
        guard !sample else { return }
        if let running { return await running.value }
        let task = Task { await fetchAndAnnounce() }
        running = task
        await task.value
        running = nil
    }

    /// Appelé quand l'app est réveillée pour autre chose (envoi confirmé), au plus toutes les 15 minutes.
    func refreshIfDue() {
        guard !sample, lastAttempt.map({ Date().timeIntervalSince($0) >= Self.opportunisticInterval }) ?? true else { return }
        lastAttempt = Date()
        var background = UIBackgroundTaskIdentifier.invalid
        let end = {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask { end() }
        Task {
            await refresh()
            end()
        }
    }

    /// Demande à iOS un réveil, au plus tôt dans 30 minutes. Il peut venir bien plus tard, ou jamais.
    func scheduleBackgroundRefresh() {
        guard !sample else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { NSLog("mnemo health schedule error: %@", String(describing: error)) }
    }

    private func fetchAndAnnounce() async {
        lastAttempt = Date()
        do {
            let report = try await RemoteConversationSource().health()
            state.succeeded(HealthState.checkedStale(report, at: Date()))
        } catch let error as HealthFetchError {
            if Task.isCancelled { return }
            state.failed(error, at: Date())
        } catch {
            return
        }
        Self.save(state, Self.stateKey)
        await announce()
    }

    private func announce() async {
        let day = ParisDay.string(from: Date())
        var log = Self.load(HealthNotificationLog.self, Self.logKey) ?? HealthNotificationLog()
        let new = log.unannounced(problems, day: day)
        guard !new.isEmpty else { return }
        // L'app ne demande rien ici : sans autorisation déjà donnée, seul le bandeau signale le problème.
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = "Mnemo: synchronisation problem"
        content.body = new.prefix(3).map(\.message).joined(separator: " · ")
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: Self.notificationPrefix + "problem",
                                                       content: content, trigger: nil))
        } catch { return }
        log.announced(new, day: day)
        Self.save(log, Self.logKey)
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private static func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
}

#if DEBUG
/// `-sampleData -sampleHealth` : un problème d'exemple, pour les captures. Sans ce dernier, tout va bien.
enum SampleHealth {
    static var report: HealthReport {
        let today = { SampleConversationSource.date(hour: $0, minute: $1) }
        let late = DebugOptions.has("-sampleHealth")
        let lastExport = late ? today(16, 0).addingTimeInterval(-23 * 3600) : today(10, 51)
        return HealthReport(
            checkedAt: today(16, 28),
            problems: late ? [.init(code: "export_late", message: "Mac export is late: no success since yesterday",
                                    since: today(14, 5))] : [],
            lastExport: lastExport, lastSegment: today(16, 27), lastTranscription: today(16, 26),
            lastOverview: today(9, 20), sources: ["mail": lastExport, "notes": today(9, 52)])
    }
}
#endif
