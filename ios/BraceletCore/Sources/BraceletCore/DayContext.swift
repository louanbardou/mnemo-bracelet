import Foundation

// Recoupements d'un bloc de la vue d'ensemble. Tous les textes viennent de messages, de mails ou de pages
// web : ils ne sont pas fiables et doivent être affichés tels quels.

/// Ce qui relie un fait extérieur à ce qui a été entendu.
public struct ContextLink: Decodable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case call = "appel"
        case concordant
        /// Seulement simultané : aucun lien établi.
        case sameMoment = "meme_moment"
    }

    public var kind: Kind
    public var source: String
    public var time: Date?
    public var label: String
    public var detail: String

    public init(kind: Kind, source: String, time: Date?, label: String, detail: String = "") {
        self.kind = kind
        self.source = source
        self.time = time
        self.label = label
        self.detail = detail
    }

    private enum Keys: String, CodingKey { case kind, source, time_ms, label, detail }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        // Un type inconnu est rangé dans le plus faible : on n'affirme jamais plus que le serveur.
        kind = Kind(rawValue: try values.decode(String.self, forKey: .kind)) ?? .sameMoment
        source = (try? values.decode(String.self, forKey: .source)) ?? ""
        time = dateFromMilliseconds(try? values.decode(Double.self, forKey: .time_ms))
        label = try values.decode(String.self, forKey: .label)
        detail = (try? values.decode(String.self, forKey: .detail)) ?? ""
    }

    public var sourceName: String { Self.sourceNames[source] ?? "Other source" }
    public var category: Category { Category.allCases.first { $0.sources.contains(source) } ?? .other }

    private static let sourceNames = [
        "calls": "Phone", "whatsapp_calls": "WhatsApp call", "whatsapp": "WhatsApp", "imessage": "iMessage",
        "mail": "Mail", "calendar": "Calendar", "safari": "Safari", "chrome": "Chrome",
        "mac_usage": "Mac activity", "claude_code": "Claude Code", "git": "Git", "notes": "Notes",
        "obsidian": "Obsidian", "reminders": "Reminders", "spotify": "Spotify", "zoom": "Zoom",
    ]

    /// Regroupement du contexte, dans l'ordre d'affichage.
    public enum Category: CaseIterable, Sendable {
        case calls, messages, agenda, web, work, music, other

        public var title: String {
            switch self {
            case .calls: return "Calls and meetings"
            case .messages: return "Messages and mail"
            case .agenda: return "Calendar and reminders"
            case .web: return "Web"
            case .work: return "Mac and notes"
            case .music: return "Music"
            case .other: return "Other"
            }
        }

        var sources: [String] {
            switch self {
            case .calls: return ["calls", "whatsapp_calls", "zoom"]
            case .messages: return ["whatsapp", "imessage", "mail"]
            case .agenda: return ["calendar", "reminders"]
            case .web: return ["safari", "chrome"]
            case .work: return ["mac_usage", "claude_code", "git", "notes", "obsidian"]
            case .music: return ["spotify"]
            case .other: return []
            }
        }
    }
}

/// Un sujet du bloc, avec son heure et ses recoupements.
public struct BlockElement: Decodable, Hashable, Sendable {
    public var text: String
    public var time: Date?
    public var links: [ContextLink]

    public init(text: String, time: Date?, links: [ContextLink] = []) {
        self.text = text
        self.time = time
        self.links = links
    }

    private enum Keys: String, CodingKey { case text, time_ms, links }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        text = try values.decode(String.self, forKey: .text)
        time = dateFromMilliseconds(try? values.decode(Double.self, forKey: .time_ms))
        links = (try? values.decode(LossyArray<ContextLink>.self, forKey: .links))?.elements ?? []
    }
}

/// Une des lignes (5 au plus) de la carte ouverte : un ou plusieurs sujets regroupés par le serveur.
public struct BlockPoint: Decodable, Hashable, Sendable {
    public var text: String
    public var time: Date?
    /// Positions des sujets regroupés dans « All details ».
    public var elementIndexes: [Int]
    public var links: [ContextLink]

    public init(text: String, time: Date?, elementIndexes: [Int], links: [ContextLink] = []) {
        self.text = text
        self.time = time
        self.elementIndexes = elementIndexes
        self.links = links
    }

    private enum Keys: String, CodingKey { case text, time_ms, element_indexes, links }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        text = try values.decode(String.self, forKey: .text)
        time = dateFromMilliseconds(try? values.decode(Double.self, forKey: .time_ms))
        elementIndexes = (try? values.decode([Int].self, forKey: .element_indexes)) ?? []
        // Un point ne porte que des appels et des contenus concordants : la simultanéité seule (et tout type
        // inconnu) n'y est jamais montrée.
        links = ((try? values.decode(LossyArray<ContextLink>.self, forKey: .links))?.elements ?? [])
            .filter { $0.kind != .sameMoment }
    }

    /// Les points à montrer, ou rien (affichage détaillé) s'ils ne couvrent pas exactement tous les sujets.
    public static func usable(_ points: [BlockPoint]?, subjectCount: Int) -> [BlockPoint] {
        guard let points, !points.isEmpty,
              points.flatMap(\.elementIndexes).sorted() == Array(0..<subjectCount) else { return [] }
        return points
    }
}

private func dateFromMilliseconds(_ value: Double?) -> Date? {
    guard let value, value > 0 else { return nil }
    return Date(timeIntervalSince1970: value / 1000)
}

/// Champ facultatif : une forme inattendue donne `nil` au lieu de faire échouer toute la journée.
public struct Lenient<Value: Decodable>: Decodable {
    public let value: Value?
    public init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// Liste dont les entrées illisibles sont ignorées.
public struct LossyArray<Element: Decodable>: Decodable {
    public let elements: [Element]
    public init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !list.isAtEnd {
            if let element = try list.decode(Lenient<Element>.self).value { result.append(element) }
        }
        elements = result
    }
}
