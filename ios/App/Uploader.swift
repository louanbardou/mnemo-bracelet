import BraceletCore
import CryptoKit
import Foundation

/// Envoie chaque segment terminé au serveur, en session d'arrière-plan. Un segment n'est marqué « envoyé »
/// que si le serveur renvoie le même SHA-256. En cas d'échec, le fichier reste et sera renvoyé.
@MainActor
final class Uploader: NSObject, ObservableObject {
    static let sessionIdentifier = "bracelet.upload"
    private static let base = ServerConfig.url("segments/")

    @Published private(set) var pending = 0
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var revision = 0

    /// Fournit les fichiers terminés (jamais celui en cours d'écriture).
    var closedSegments: () -> [URL] = { [] }
    var backgroundCompletion: (() -> Void)?
    /// Examine chaque segment avant son premier envoi.
    var musicFilter: MusicFilter?

    private let token = (Bundle.main.object(forInfoDictionaryKey: "BraceletUploadToken") as? String) ?? ""
    private var session: URLSession!
    private var responses: [Int: Data] = [:]
    private var sweeping = false

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }

    private static let listeningURL = ServerConfig.url("listening")
    private var reportingListening = false

    /// Temps d'écoute du micro par session (trames, silences compris). Le serveur garde le maximum :
    /// renvoyer la même chose est sans effet. `done` n'est appelé qu'après confirmation.
    func reportListening(_ frames: [UInt32: Int], done: @escaping ([UInt32: Int]) -> Void) {
        guard !token.isEmpty, !frames.isEmpty, !reportingListening else { return }
        reportingListening = true
        var request = URLRequest(url: Self.listeningURL, timeoutInterval: 20)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "sessions": frames.map { ["session": Int($0.key), "frames": $0.value] }])
        Task {
            let response = try? await URLSession.shared.data(for: request).1
            reportingListening = false
            if (response as? HTTPURLResponse)?.statusCode == 200 { done(frames) }
        }
    }

    func sweep() {
        let waiting = closedSegments().filter { !UploadMarker.isSent($0) }
        pending = waiting.count
        guard !token.isEmpty else { lastError = "Clé d'envoi absente de cette version de l'app."; return }
        guard !sweeping, !waiting.isEmpty else { return }
        sweeping = true
        Task {
            let running = Set(await session.allTasks.filter { $0.state == .running || $0.state == .suspended }
                .compactMap(\.taskDescription))
            // Les plus anciens d'abord, quelques-uns à la fois ; la suite part au fil des confirmations.
            var free = max(0, 4 - running.count)
            var rewritten = false
            for url in waiting.reversed().filter({ !running.contains($0.lastPathComponent) }) {
                guard free > 0 else { break }
                let decision = await musicFilter?.check(url) ?? .send
                if decision == .offline { break }
                if decision == .removed { rewritten = true }
                guard decision == .send, let data = try? Data(contentsOf: url) else { continue }
                free -= 1
                var request = URLRequest(url: Self.base.appendingPathComponent(url.lastPathComponent))
                request.httpMethod = "PUT"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                 forHTTPHeaderField: "X-SHA256")
                let task = session.uploadTask(with: request, fromFile: url)
                task.taskDescription = url.lastPathComponent
                task.resume()
            }
            sweeping = false
            if rewritten {
                // Les parties gardées partent tout de suite.
                revision += 1
                sweep()
            }
        }
    }

    private func finished(_ task: URLSessionTask, error: Error?) {
        let body = responses.removeValue(forKey: task.taskIdentifier) ?? Data()
        guard let name = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let acknowledged = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["sha256"] as? String
        if error == nil, status == 200, acknowledged != nil,
           acknowledged == task.originalRequest?.value(forHTTPHeaderField: "X-SHA256") {
            if let url = closedSegments().first(where: { $0.lastPathComponent == name }) {
                UploadMarker.markSent(url, protection: RecordingStore.protection)
            }
            lastSuccess = Date()
            lastError = nil
            revision += 1
            sweep()
            HealthMonitor.shared.refreshIfDue()  // l'app est réveillée : l'occasion de vérifier le reste
        } else {
            // Pas de nouvel essai immédiat : le prochain balayage (minuterie, nouveau segment, retour dans l'app) s'en charge.
            switch status {
            case 401: lastError = "Le serveur refuse la clé."
            case 507: lastError = "Disque du serveur plein : les fichiers restent sur l'iPhone."
            case .some(let code): lastError = "Envoi refusé (code \(code))."
            case nil: lastError = error?.localizedDescription ?? "Serveur injoignable."
            }
            pending = closedSegments().filter { !UploadMarker.isSent($0) }.count
        }
    }
}

extension Uploader: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated { responses[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { finished(task, error: error) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            backgroundCompletion?()
            backgroundCompletion = nil
        }
    }
}
