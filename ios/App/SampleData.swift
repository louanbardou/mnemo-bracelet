// DEBUG only: nothing in this file exists in a Release build.
#if DEBUG
import BraceletCore
import Foundation

/// Launch arguments for visual comparison with the mockups:
///   -sampleData                    the mockups' sample content (controls do nothing)
///   -sampleState <name>            with -sampleData: low, critical, paused, charging, usb, outofrange, off, noaudio
///   -tab ask|day|settings          initial tab
///   -deleteNow N                   with -sampleData -tab day: deletes the Nth card (counted over the
///                                  overview cards if the day has them, else conversation rows)
///   -deleteResult <name>           with -sampleData: network, error, slow (default: deleted)
///   -openConversation              with -sampleData -tab day: opens "Demo date"
///   -daysBack N                    with -tab day: starts N days back (1 has the sample overview)
///   -openBlock N                   with -tab day: expands the Nth overview card (0 = newest)
///   -openLinks                     with -openBlock: opens the first element's links and one detail
///   -openContext                   with -openBlock: opens "Context at the time"
///   -openPoint                     with -openBlock: shows the links of the first point that has some
///   -openDetail                    with -openBlock: opens "All details" (implied by -openLinks)
///   -openScreen <name>             with -tab settings: bracelet, recordings, diagnostics, preferences
///   -museDraft <text>              with -sampleData -tab ask: prefills the field
///   -askDraft <text>               same as -museDraft
///   -museChecked                   with a draft: checks "M"
///   -webChecked                    with a draft: checks "Web" (after "M" if both: "Web" wins)
///   -museSend, -askSend            with a draft: sends once, as a tap would
///   -askResult <name>              with -sampleData: error, slow (default: answers)
///   -museResult <name>             with -sampleData: network, busy, error, slow (default: received)
enum DebugOptions {
    private static let arguments = ProcessInfo.processInfo.arguments

    static func value(after flag: String) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    static func has(_ flag: String) -> Bool { arguments.contains(flag) }

    static let sampleData = has("-sampleData")

    static var sampleStatus: BraceletStatus? {
        guard sampleData else { return nil }
        var s = BraceletStatus(link: .ready, intent: .recording, paired: true, receivingAudio: true,
                               batteryPercent: 78, usbPowered: false, charging: false, canRecord: true,
                               lastSync: SampleConversationSource.date(hour: 16, minute: 29), pending: 0,
                               batteryCaption: "Battery · sample value", isSample: true)
        guard let state = value(after: "-sampleState") else { return s }
        s.batteryCaption = nil
        switch state {
        case "low": s.batteryPercent = 28
        case "critical": s.batteryPercent = 12
        case "paused": s.intent = .paused
        case "charging": s.intent = .paused; s.charging = true; s.usbPowered = true; s.batteryPercent = nil
        case "usb": s.intent = .stopped; s.usbPowered = true; s.batteryPercent = nil
        case "outofrange": s.link = .connecting; s.batteryPercent = nil; s.pending = 3
        case "off": s.intent = .stopped
        case "noaudio": s.receivingAudio = false
        default: break
        }
        return s
    }
}

/// Ne fait aucun appel réseau.
struct SampleMuseSender: MuseSender {
    func send(clientID: String, request: String) async throws {
        let result = DebugOptions.value(after: "-museResult")
        try await Task.sleep(for: .seconds(result == "slow" ? 600 : 0.6))
        NSLog("mnemo sample muse send, client_id %@", clientID)
        switch result {
        case "network": throw MuseSendFailure(status: nil)
        case "busy": throw MuseSendFailure(status: 429)
        case "error": throw MuseSendFailure(status: 500)
        default: return
        }
    }
}

struct SampleConversationSource: ConversationDataSource {
    static func date(hour: Int, minute: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: hour, minute: minute))!
    }

    var canAsk: Bool { true }
    var hasSummaries: Bool { true }
    var note: String? { "sample data" }
    var today: Date { Self.date(hour: 17, minute: 0) }

    var latestExchange: AskExchange? {
        AskExchange(
            question: "What date did we pick for the demo?",
            answer: "The demo is set for **Thursday at 2 pm**.\n\n**How it was decided**\n- Wednesday was suggested first.\n- It was then moved to Thursday.\n\nNothing else about the demo was found.",
            sources: [
                Quote(when: "Today · 11:42", text: "“Let’s do the demo on Thursday at 2 pm after all.”"),
                Quote(when: "Today · 09:15", text: "“Wednesday would be better for the demo.”"),
            ])
    }

    /// Ne fait aucun appel réseau. Avec `web`, des sources inventées, adresses comprises.
    func ask(_ question: String, web: Bool) async throws -> AskExchange {
        let result = DebugOptions.value(after: "-askResult")
        try await Task.sleep(for: .seconds(result == "slow" ? 600 : 0.6))
        NSLog("mnemo sample ask, web %d", web ? 1 : 0)
        if result == "error" { throw RemoteConversationSource.Failure(message: "The server couldn’t answer (code 500).") }
        guard web else { return latestExchange! }
        return AskExchange(
            question: question,
            answer: "La démo est **jeudi à 14 h**. Page citée : [site](https://example.invalid/a) https://example.invalid/b www.example.invalid",
            sources: [
                Quote(timeParis: "2026-11-28 11:42:00", text: "On fait la démo jeudi à 14 h.", uncertain: false),
                Quote(timeParis: "0000-00-00 00:00:00",
                      text: "[web] Page d’essai : https://example.invalid/page [lien](https://example.invalid) www.example.invalid",
                      uncertain: false),
            ])
    }

    func conversations(on day: Date) async -> [Conversation] { await report(on: day).conversations }

    func report(on day: Date) async -> DayReport {
        await MainActor.run { Self.unfiltered(on: day).removing(Self.removed) }
    }

    /// Ce qui a été « supprimé » depuis le lancement, en mémoire seulement.
    @MainActor private static var removed = Removal()

    /// Ne fait aucun appel réseau.
    @MainActor func delete(_ target: DeletionTarget) async throws -> Int {
        let result = DebugOptions.value(after: "-deleteResult")
        try await Task.sleep(for: .seconds(result == "slow" ? 600 : 0.8))
        NSLog("mnemo sample delete %@", String(decoding: try target.body(), as: UTF8.self))
        switch result {
        case "network": throw DeletionFailure.network
        case "error": throw DeletionFailure.status(500)
        default: break
        }
        let days = [today, Self.past(12, 0)].map { Self.unfiltered(on: $0).removing(Self.removed) }
        var count = 0
        for report in days {
            let removal = report.removal(of: target)
            let left = report.removing(removal)
            count += report.conversations.count - left.conversations.count + report.overview.count - left.overview.count
            Self.removed.formUnion(removal)
        }
        return count
    }

    private static func unfiltered(on day: Date) -> DayReport {
        guard Calendar.current.isDate(day, inSameDayAs: past(12, 0)) else {
            return DayReport(conversations: all(on: day))
        }
        return pastReport
    }

    private static func milliseconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    /// La veille du jour d'exemple. Prénoms et faits inventés.
    private static func past(_ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: -1, to: date(hour: hour, minute: minute))!
    }

    private static let pastReport: DayReport = {
        let talk = Conversation(start: past(18, 5), title: "Maquette du site", summary: "Relecture de la page d’accueil.",
                                minutes: 14, languages: ["FR"], detail: ConversationDetail(summary: "Relecture.", tasks: [], excerpts: []),
                                remoteID: 101, hasRemoteDetail: false)
        let links = [
            ContextLink(kind: .call, source: "whatsapp_calls", time: past(18, 2), label: "Appel avec Camille",
                        detail: "Appel sortant de 21 minutes."),
            ContextLink(kind: .concordant, source: "git", time: past(18, 20), label: "Commit « nouvelle page d’accueil »",
                        detail: "Texte d’essai non fiable : [ne pas toucher](https://example.invalid) **sans gras** www.example.invalid"),
        ]
        let context = [
            ContextLink(kind: .call, source: "calls", time: past(19, 33), label: "Appel (contact non identifié)",
                        detail: "Appel de 2 minutes."),
            ContextLink(kind: .sameMoment, source: "calendar", time: past(18, 30), label: "Agenda : Répétition démo",
                        detail: "Prévu de 18:30 à 19:00."),
        ]
        let subjects: [(String, Int, Int)] = [
            ("La page d’accueil est raccourcie à deux sections.", 18, 7), ("Le titre principal reste à revoir.", 18, 10),
            ("Les couleurs de la maquette sont gardées.", 18, 16), ("Répétition de la démo prévue jeudi à 14 h.", 18, 24),
            ("La salle de répétition est à réserver.", 18, 27),
            ("Le texte de présentation est à rendre avant mercredi soir.", 18, 40), ("Sa longueur est discutée.", 18, 48),
            ("Ordre de la démo choisi.", 19, 12), ("La recherche est montrée en premier.", 19, 14),
            ("Les réglages sont montrés ensuite.", 19, 17), ("Le son est à tester.", 19, 25),
            ("Deux captures d’écran sont à préparer.", 19, 28), ("Liste des questions probables.", 19, 31),
            ("Idée d’une courte vidéo de secours.", 19, 36),
        ]
        let details = subjects.enumerated().map { index, item in
            BlockElement(text: item.0, time: past(item.1, item.2), links: index == 0 ? links : [])
        }
        let evening = OverviewBlock(
            period: "Evening", title: "Page d’accueil et préparation de la démo", start: past(18, 0), end: past(19, 40),
            recap: "Relecture de la maquette avec Camille, puis choix de l’ordre de la démo.",
            subjects: details.map(\.text),
            tasks: ["Envoyer la maquette à Noor", "Réserver la salle de répétition", "Relire le texte de la page d’accueil",
                    "Préparer deux captures d’écran", "Confirmer l’heure avec Alex", "Mettre à jour l’agenda",
                    "Tester le son", "Noter les questions probables"],
            conversations: [talk],
            elements: details,
            context: context,
            people: ["Camille"],
            points: [
                BlockPoint(text: "Page d’accueil raccourcie à deux sections, titre à revoir", time: past(18, 7),
                           elementIndexes: [0, 1, 2], links: links),
                BlockPoint(text: "Répétition démo jeudi à 14 h ; salle à réserver", time: past(18, 24),
                           elementIndexes: [3, 4]),
                BlockPoint(text: "Texte de présentation à rendre avant mercredi soir", time: past(18, 40),
                           elementIndexes: [5, 6]),
                BlockPoint(text: "Ordre de la démo choisi : recherche d’abord, réglages ensuite", time: past(19, 12),
                           elementIndexes: [7, 8, 9], links: [links[1]]),
                BlockPoint(text: "Son, captures d’écran et questions probables (+1 autre)", time: past(19, 25),
                           elementIndexes: [10, 11, 12, 13]),
            ],
            startMs: milliseconds(past(18, 0)), day: ParisDay.string(from: past(12, 0)))
        func plain(_ period: String, _ title: String, _ start: Date, _ end: Date, _ recap: String,
                   tasks: [String] = [], people: [String] = []) -> OverviewBlock {
            OverviewBlock(period: period, title: title, start: start, end: end, recap: recap,
                          subjects: [recap], tasks: tasks, conversations: [], people: people,
                          startMs: milliseconds(start), day: ParisDay.string(from: past(12, 0)))
        }
        return DayReport(conversations: [talk], overview: [
            plain("Morning", "Organisation de la semaine", past(8, 30), past(10, 10),
                  "Liste des priorités et répartition des tâches avant la démo de la semaine."),
            plain("Midday", "Déjeuner et idées de voyage", past(12, 15), past(13, 30),
                  "Discussion sur les dates possibles et le budget d’un week-end.", tasks: ["Comparer les trains"]),
            plain("Afternoon", "Recherche vocale", past(14, 0), past(17, 30),
                  "Essais d’une recherche plus simple, avec deux pistes à comparer demain.",
                  people: ["Alex", "Noor", "Camille"]),
            evening,
        ])
    }()

    static func all(on day: Date) -> [Conversation] {
        guard Calendar.current.isDate(day, inSameDayAs: date(hour: 12, minute: 0)) else { return [] }
        return [
            Conversation(start: date(hour: 9, minute: 15), title: "Demo preparation",
                         summary: "Choosing the content; Wednesday is suggested.", minutes: 12, languages: ["FR"],
                         remoteID: 1, hasRemoteDetail: false),
            Conversation(start: date(hour: 11, minute: 42), title: "Demo date",
                         summary: "The demo is set for Thursday, 2 pm.", minutes: 4, languages: ["FR", "EN"],
                         detail: ConversationDetail(
                            summary: "Demo moved to **Thursday, 2 pm**.",
                            tasks: ["Check the demo content"],
                            excerpts: ["« Finalement on fait la démo jeudi, à 14 h. »",
                                       "“Fine, I’ll check the content before then.”"]),
                         remoteID: 2, hasRemoteDetail: false),
            Conversation(start: date(hour: 15, minute: 30), title: "App idea",
                         summary: "Discussion about a simpler voice search.", minutes: 18, languages: ["ES", "DE"],
                         remoteID: 3, hasRemoteDetail: false),
        ]
    }
}
#endif
