import BraceletCore
import Foundation
import SwiftUI

/// « Ask » : la question part au serveur (/bracelet/api/ask sur votre serveur), où l'agent cherche dans le journal.
/// « Day » : le journal du serveur, heure par heure (jour à l'heure de Paris).
struct RemoteConversationSource: ConversationDataSource, MuseSender {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let endpoint = ServerConfig.url("ask")
    private let key = (Bundle.main.object(forInfoDictionaryKey: "BraceletReadToken") as? String) ?? ""

    var canAsk: Bool { !key.isEmpty }
    var hasSummaries: Bool { !key.isEmpty }
    var note: String? { nil }
    var today: Date { Date() }
    var latestExchange: AskExchange? { nil }
    func conversations(on day: Date) async -> [Conversation] { await report(on: day).conversations }

    private static let base = ServerConfig.url("").absoluteString
    /// Une seule session, sans cache ni cookies sur le disque.
    private static let session = URLSession(configuration: .ephemeral)

    private func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        var request = URLRequest(url: URL(string: Self.base + path)!, timeoutInterval: 30)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure(message: "The server couldn’t answer (code \(status)).") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// État des synchronisations (même clé de lecture que Day).
    func health() async throws -> HealthReport {
        var request = URLRequest(url: URL(string: Self.base + "health")!, timeoutInterval: 20)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .dataNotAllowed {
            throw HealthFetchError.offline
        } catch {
            throw HealthFetchError.network
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let report = try? HealthReport.decode(data) else { throw HealthFetchError.server(status) }
        return report
    }

    private struct DayReply: Decodable {
        struct Hour: Decodable {
            let hour: Int; let transcribed_s: Double; let waiting_s: Double
            let received_s: Double?; let elapsed_s: Double?
            let listened_s: Double?; let sent_logged_s: Double?; let kept_logged_s: Double?
        }
        struct Item: Decodable {
            let id: Int; let start_ms: Double; let minutes: Int
            let languages: [String]; let title: String; let summary: String
        }
        struct Block: Decodable {
            let period: String; let title: String; let start_ms: Int; let end_ms: Double
            let subjects: [String]; let tasks: [String]; let conversation_ids: [Int]; let recap: String?
            // Facultatifs, et tolérants : une forme inattendue ne fait pas échouer la journée.
            let elements: Lenient<[BlockElement]>?
            let context: Lenient<LossyArray<ContextLink>>?
            let people: Lenient<LossyArray<String>>?
            let points: Lenient<[BlockPoint]>?
        }
        let hours: [Hour]
        let overview: [Block]?
        let conversations: [Item]
        let waiting_s: Double
        let transcribed_until_ms: Double?
    }

    func report(on day: Date) async -> DayReport {
        let date = ParisDay.string(from: day)
        do {
            let reply = try await get("day?date=" + date, as: DayReply.self)
            let conversations = reply.conversations.map {
                Conversation(start: Date(timeIntervalSince1970: $0.start_ms / 1000), title: $0.title, summary: $0.summary,
                             minutes: $0.minutes, languages: $0.languages, detail: nil, remoteID: $0.id)
            }
            return DayReport(
                conversations: conversations,
                // Un bloc fait uniquement de bruit n'est pas affiché.
                overview: (reply.overview ?? []).filter { !$0.subjects.isEmpty }.map { block in
                    OverviewBlock(period: block.period, title: block.title,
                                  start: Date(timeIntervalSince1970: Double(block.start_ms) / 1000),
                                  end: Date(timeIntervalSince1970: block.end_ms / 1000),
                                  recap: block.recap ?? block.subjects.joined(separator: " · "),
                                  subjects: block.subjects, tasks: block.tasks,
                                  conversations: conversations.filter { block.conversation_ids.contains($0.remoteID ?? -1) },
                                  elements: block.elements?.value ?? [],
                                  context: block.context?.value?.elements ?? [],
                                  people: block.people?.value?.elements ?? [],
                                  points: BlockPoint.usable(block.points?.value, subjectCount: block.subjects.count),
                                  startMs: block.start_ms, day: date)
                },
                hours: reply.hours.map {
                    HourActivity(hour: $0.hour, transcribedSeconds: $0.transcribed_s, waitingSeconds: $0.waiting_s,
                                 receivedSeconds: $0.received_s ?? 0, elapsedSeconds: $0.elapsed_s ?? 0,
                                 funnel: Funnel(listened: $0.listened_s ?? 0, sent: $0.sent_logged_s ?? 0, kept: $0.kept_logged_s ?? 0))
                },
                waitingSeconds: reply.waiting_s,
                transcribedUntil: reply.transcribed_until_ms.map { Date(timeIntervalSince1970: $0 / 1000) })
        } catch {
            NSLog("mnemo day error: %@", String(describing: error))
            return DayReport(conversations: [], failure: error.localizedDescription)
        }
    }

    func delete(_ target: DeletionTarget) async throws -> Int {
        var request = URLRequest(url: URL(string: Self.base + "delete")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try target.body()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            NSLog("mnemo delete error: %@", String(describing: error))
            throw DeletionFailure.network
        }
        return try DeletionTarget.deletedCount(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
    }

    private struct HistoryReply: Decodable {
        struct Day: Decodable {
            let date: String; let received_s: Double; let speech_s: Double; let elapsed_s: Double
            let listened_s: Double?; let sent_logged_s: Double?; let kept_logged_s: Double?
        }
        let days: [Day]
    }

    func history() async throws -> [DayUsage] {
        let reply = try await get("history?days=180", as: HistoryReply.self)
        // Midi à Paris : la date reste la bonne quel que soit le fuseau du téléphone.
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Europe/Paris")
        format.dateFormat = "yyyy-MM-dd HH"
        return reply.days.compactMap { d in
            format.date(from: d.date + " 12").map {
                DayUsage(date: $0, receivedSeconds: d.received_s, speechSeconds: d.speech_s, elapsedSeconds: d.elapsed_s,
                         funnel: Funnel(listened: d.listened_s ?? 0, sent: d.sent_logged_s ?? 0, kept: d.kept_logged_s ?? 0))
            }
        }
    }

    private struct DetailReply: Decodable {
        struct Line: Decodable { let time_ms: Double; let text: String; let uncertain: Bool }
        let summary: String
        let tasks: [String]
        let lines: [Line]
    }

    func detail(id: Int) async throws -> ConversationDetail {
        let reply = try await get("conversation?id=\(id)", as: DetailReply.self)
        // Texte issu de la transcription : affiché tel quel, sans liens Markdown.
        let summary = reply.summary.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "://", with: ":⁄⁄")
        return ConversationDetail(summary: summary, tasks: reply.tasks, excerpts: reply.lines.map {
            Formats.time.string(from: Date(timeIntervalSince1970: $0.time_ms / 1000)) + "  " + $0.text + ($0.uncertain ? "  (uncertain)" : "")
        })
    }

    private struct Reply: Decodable {
        struct Source: Decodable {
            let time_paris: String
            let text: String
            let uncertain_transcription: Bool?
        }
        let answer: String?
        let found: Bool?
        let unsupported: Bool?
        let sources: [Source]?
        let error: String?
    }

    /// Publie le texte tel quel pour l'agent externe. Seul un 202 vaut réception.
    func send(clientID: String, request text: String) async throws {
        var request = URLRequest(url: URL(string: Self.base + "task")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["client_id": clientID, "request": text])
        let response: URLResponse
        do {
            (_, response) = try await Self.session.data(for: request)
        } catch {
            throw MuseSendFailure(status: nil)
        }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 202 else { throw MuseSendFailure(status: status) }
    }

    func ask(_ question: String, web: Bool) async throws -> AskExchange {
        var request = URLRequest(url: Self.endpoint, timeoutInterval: AskWeb.timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try AskWeb.body(question: question, web: web)
        let configuration = URLSessionConfiguration.ephemeral // ni cache ni cookies sur le disque
        configuration.timeoutIntervalForRequest = AskWeb.timeout
        let (data, response) = try await URLSession(configuration: configuration).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard status == 200, let reply, let answer = reply.answer else {
            switch (status, reply?.error) {
            case (_, "not_signed_in"): throw Failure(message: "The assistant is not signed in to Claude on the server yet.")
            case (401, _): throw Failure(message: "The server refused the key.")
            case (429, _): throw Failure(message: "Busy or daily limit reached. Try again later.")
            default: throw Failure(message: "The server couldn’t answer (code \(status)).")
            }
        }
        // La réponse du modèle est affichée comme texte : on neutralise la syntaxe Markdown (liens compris),
        // sauf le gras.
        let safe = answer.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: "://", with: ":⁄⁄")
        let warning = (reply.unsupported ?? false) ? "\n\nNo source supports this answer: don’t rely on it." : ""
        let quotes = (reply.sources ?? []).map {
            Quote(timeParis: $0.time_paris, text: $0.text, uncertain: $0.uncertain_transcription == true)
        }
        return AskExchange(question: question, answer: safe + warning, sources: quotes)
    }
}
