import BraceletCore
import SwiftUI

// Ask, Day and the conversation detail have no backend yet. They are driven by these models and by
// `ConversationDataSource`; the shipping app uses `UnavailableConversationSource`.

struct Quote: Identifiable {
    let id = UUID()
    /// For example "Today · 11:42".
    var when: String
    var text: String
    /// Source trouvée sur le web : affichée avec un globe.
    var web = false
}

extension Quote {
    /// Une source telle que le serveur la renvoie.
    init(timeParis: String, text: String, uncertain: Bool) {
        let webText = AskWeb.sourceText(text)
        // Date inconnue (« 0000-00-00… ») pour une page web : rien à afficher de plus que « Web ».
        let when = webText != nil && (timeParis.isEmpty || timeParis.hasPrefix("0000"))
            ? "Web" : String(timeParis.dropLast(3))
        self.init(when: when + (uncertain ? " · uncertain" : ""),
                  text: webText ?? "“\(text)”", web: webText != nil)
    }
}

struct AskExchange {
    var question: String
    /// Inline Markdown (bold only).
    var answer: String
    var sources: [Quote]
}

struct ConversationDetail {
    /// Inline Markdown (bold only).
    var summary: String
    var tasks: [String]
    /// Quotes in their original language, already punctuated.
    var excerpts: [String]
}

struct Conversation: Identifiable, Hashable {
    static func == (a: Conversation, b: Conversation) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    let id = UUID()
    var start: Date
    var title: String
    var summary: String
    var minutes: Int
    var languages: [String]
    var detail: ConversationDetail?
    /// Identifiant sur le serveur : le détail est alors chargé à l'ouverture.
    var remoteID: Int?
    /// Faux pour les données d'exemple : leur identifiant ne sert qu'à la suppression.
    var hasRemoteDetail = true
    var canOpen: Bool { detail != nil || (remoteID != nil && hasRemoteDetail) }
    /// Identité de la ligne, la même d'un rafraîchissement à l'autre (`id` change à chaque réponse).
    var rowKey: String { remoteID.map { DeletionTarget.conversations([$0]).key } ?? id.uuidString }
    var deletionTarget: DeletionTarget? { remoteID.map { .conversations([$0]) } }
}

struct HourActivity: Identifiable {
    var hour: Int
    var transcribedSeconds: Double
    var waitingSeconds: Double
    /// Audio envoyé par le bracelet (après son seuil sonore).
    var receivedSeconds: Double = 0
    /// Temps d'horloge déjà écoulé dans cette heure.
    var elapsedSeconds: Double = 0
    var funnel = Funnel()
    /// Parole retenue par FireRedVAD sur le serveur.
    var speechSeconds: Double { transcribedSeconds + waitingSeconds }
    var id: Int { hour }
}

struct DayUsage: Identifiable {
    var date: Date
    var receivedSeconds: Double
    var speechSeconds: Double
    var elapsedSeconds: Double
    var funnel = Funnel()
    var id: Date { date }
}

/// Écoute du micro → envoyé par le bracelet → gardé par FireRedVAD, sur le même son.
struct Funnel {
    var listened: Double = 0
    var sent: Double = 0
    var kept: Double = 0
    var isEmpty: Bool { listened == 0 && sent == 0 }
    static func + (a: Funnel, b: Funnel) -> Funnel {
        Funnel(listened: a.listened + b.listened, sent: a.sent + b.sent, kept: a.kept + b.kept)
    }
}

/// Un bloc de la vue d'ensemble faite la nuit.
struct OverviewBlock: Identifiable {
    var period: String
    var title: String
    var start: Date
    var end: Date
    var recap: String
    var subjects: [String]
    var tasks: [String]
    var conversations: [Conversation]
    /// Un par sujet, dans le même ordre ; vide avec un ancien serveur.
    var elements: [BlockElement] = []
    /// Ce qui s'est passé d'autre pendant le bloc.
    var context: [ContextLink] = []
    /// Prénoms des personnes des appels rattachés.
    var people: [String] = []
    /// 5 lignes au plus, qui couvrent tous les sujets ; vide avec un ancien serveur.
    var points: [BlockPoint] = []
    /// Le `start_ms` brut du serveur et la journée demandée : ils désignent le bloc à supprimer.
    var startMs: Int
    var day: String
    var id: Date { start }
    var deletionTarget: DeletionTarget { .block(date: day, startMs: startMs) }
}

struct DayReport {
    var conversations: [Conversation]
    /// La plus ancienne d'abord ; vide tant que la nuit n'est pas passée.
    var overview: [OverviewBlock] = []
    var hours: [HourActivity] = []
    var waitingSeconds: Double = 0
    var transcribedUntil: Date?
    var failure: String?

    /// Ce que cette suppression fait disparaître.
    func removal(of target: DeletionTarget) -> Removal {
        Removal(target, blocks: overview.map { ($0.startMs, $0.conversations.compactMap(\.remoteID)) })
    }

    func removing(_ removal: Removal) -> DayReport {
        func kept(_ list: [Conversation]) -> [Conversation] {
            list.filter { !removal.hides(conversationID: $0.remoteID) }
        }
        var report = self
        report.conversations = kept(conversations)
        report.overview = overview.filter { !removal.hides(blockStartMs: $0.startMs) }.map { block in
            var block = block
            block.conversations = kept(block.conversations)
            return block
        }
        return report
    }
}

protocol ConversationDataSource {
    var canAsk: Bool { get }
    var hasSummaries: Bool { get }
    /// Appended to the Day subtitle, for example "sample data".
    var note: String? { get }
    /// The date the source considers to be today.
    var today: Date { get }
    var latestExchange: AskExchange? { get }
    /// `web` autorise la recherche sur internet pour cette question.
    func ask(_ question: String, web: Bool) async throws -> AskExchange
    func conversations(on day: Date) async -> [Conversation]
    func report(on day: Date) async -> DayReport
    func history() async throws -> [DayUsage]
    func detail(id: Int) async throws -> ConversationDetail
    /// Ne rend la main sans erreur que si le serveur a confirmé. Rend le nombre d'éléments supprimés.
    func delete(_ target: DeletionTarget) async throws -> Int
}

extension ConversationDataSource {
    func report(on day: Date) async -> DayReport { DayReport(conversations: await conversations(on: day)) }
    func history() async throws -> [DayUsage] { [] }
    func detail(id: Int) async throws -> ConversationDetail { throw UnavailableConversationSource.Unavailable() }
    func delete(_ target: DeletionTarget) async throws -> Int { throw DeletionFailure.network }
}

struct UnavailableConversationSource: ConversationDataSource {
    struct Unavailable: Error {}

    var canAsk: Bool { false }
    var hasSummaries: Bool { false }
    var note: String? { nil }
    var today: Date { Date() }
    var latestExchange: AskExchange? { nil }
    func ask(_ question: String, web: Bool) async throws -> AskExchange { throw Unavailable() }
    func conversations(on day: Date) async -> [Conversation] { [] }
}

/// Case « M » d'Ask : un envoi au serveur, sans suivi. Ne rend la main sans erreur que si le serveur
/// a confirmé la réception.
protocol MuseSender {
    func send(clientID: String, request: String) async throws
}

struct MuseSendFailure: LocalizedError {
    /// nil : pas de réponse, on ne sait pas si le serveur a reçu le texte.
    let status: Int?

    var errorDescription: String? {
        switch status {
        case nil: return "Failed: delivery not confirmed (network)."
        case 429: return "Failed: daily limit reached or server busy."
        case 401, 403: return "Failed: the server rejects the key."
        case let code?: return "Failed: server response (code \(code))."
        }
    }
}

struct UnavailableMuseSender: MuseSender {
    func send(clientID: String, request: String) async throws { throw MuseSendFailure(status: nil) }
}

private struct MuseSenderKey: EnvironmentKey {
    static let defaultValue: any MuseSender = UnavailableMuseSender()
}

extension EnvironmentValues {
    var museSender: any MuseSender {
        get { self[MuseSenderKey.self] }
        set { self[MuseSenderKey.self] = newValue }
    }
}

private struct ConversationSourceKey: EnvironmentKey {
    static let defaultValue: any ConversationDataSource = UnavailableConversationSource()
}

extension EnvironmentValues {
    var conversationSource: any ConversationDataSource {
        get { self[ConversationSourceKey.self] }
        set { self[ConversationSourceKey.self] = newValue }
    }
}
