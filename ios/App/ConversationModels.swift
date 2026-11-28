import SwiftUI

// Ask, Day and the conversation detail have no backend yet. They are driven by these models and by
// `ConversationDataSource`; the shipping app uses `UnavailableConversationSource`.

struct Quote: Identifiable {
    let id = UUID()
    /// For example "Today · 11:42".
    var when: String
    var text: String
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
    var canOpen: Bool { detail != nil || remoteID != nil }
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

struct DayReport {
    var conversations: [Conversation]
    var hours: [HourActivity] = []
    var waitingSeconds: Double = 0
    var transcribedUntil: Date?
    var failure: String?
}

protocol ConversationDataSource {
    var canAsk: Bool { get }
    var hasSummaries: Bool { get }
    /// Appended to the Day subtitle, for example "sample data".
    var note: String? { get }
    /// The date the source considers to be today.
    var today: Date { get }
    var latestExchange: AskExchange? { get }
    func ask(_ question: String) async throws -> AskExchange
    func conversations(on day: Date) async -> [Conversation]
    func report(on day: Date) async -> DayReport
    func history() async throws -> [DayUsage]
    func detail(id: Int) async throws -> ConversationDetail
}

extension ConversationDataSource {
    func report(on day: Date) async -> DayReport { DayReport(conversations: await conversations(on: day)) }
    func history() async throws -> [DayUsage] { [] }
    func detail(id: Int) async throws -> ConversationDetail { throw UnavailableConversationSource.Unavailable() }
}

struct UnavailableConversationSource: ConversationDataSource {
    struct Unavailable: Error {}

    var canAsk: Bool { false }
    var hasSummaries: Bool { false }
    var note: String? { nil }
    var today: Date { Date() }
    var latestExchange: AskExchange? { nil }
    func ask(_ question: String) async throws -> AskExchange { throw Unavailable() }
    func conversations(on day: Date) async -> [Conversation] { [] }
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

func inlineMarkdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text)) ?? AttributedString(text)
}
