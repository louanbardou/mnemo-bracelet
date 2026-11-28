// DEBUG only: nothing in this file exists in a Release build.
#if DEBUG
import Foundation

/// Launch arguments for visual comparison with the mockups:
///   -sampleData                    the mockups' sample content (controls do nothing)
///   -sampleState <name>            with -sampleData: low, critical, paused, charging, usb, outofrange, off, noaudio
///   -tab ask|day|settings          initial tab
///   -openConversation              with -sampleData -tab day: opens "Demo date"
///   -openScreen <name>             with -tab settings: bracelet, recordings, diagnostics, preferences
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
            answer: "The demo is set for **Thursday at 2 pm**. Wednesday was suggested first, then it was moved.",
            sources: [
                Quote(when: "Today · 11:42", text: "“Let’s do the demo on Thursday at 2 pm after all.”"),
                Quote(when: "Today · 09:15", text: "“Wednesday would be better for the demo.”"),
            ])
    }

    func ask(_ question: String) async throws -> AskExchange { latestExchange! }

    func conversations(on day: Date) async -> [Conversation] { Self.all(on: day) }

    static func all(on day: Date) -> [Conversation] {
        guard Calendar.current.isDate(day, inSameDayAs: date(hour: 12, minute: 0)) else { return [] }
        return [
            Conversation(start: date(hour: 9, minute: 15), title: "Demo preparation",
                         summary: "Choosing the content; Wednesday is suggested.", minutes: 12, languages: ["FR"]),
            Conversation(start: date(hour: 11, minute: 42), title: "Demo date",
                         summary: "The demo is set for Thursday, 2 pm.", minutes: 4, languages: ["FR", "EN"],
                         detail: ConversationDetail(
                            summary: "Demo moved to **Thursday, 2 pm**.",
                            tasks: ["Check the demo content"],
                            excerpts: ["« Finalement on fait la démo jeudi, à 14 h. »",
                                       "“Fine, I’ll check the content before then.”"])),
            Conversation(start: date(hour: 15, minute: 30), title: "App idea",
                         summary: "Discussion about a simpler voice search.", minutes: 18, languages: ["ES", "DE"]),
        ]
    }
}
#endif
