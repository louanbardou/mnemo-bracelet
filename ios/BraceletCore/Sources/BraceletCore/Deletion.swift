import Foundation

// Suppression d'un contenu de « Day » : la demande envoyée au serveur, sa réponse, ce qui disparaît de
// l'écran, la protection contre le rafraîchissement automatique et les règles du glissement.

/// La date d'une journée telle que le serveur l'attend : yyyy-MM-dd, à l'heure de Paris.
public enum ParisDay {
    public static func string(from date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(identifier: "Europe/Paris")
        format.dateFormat = "yyyy-MM-dd"
        return format.string(from: date)
    }
}

/// Ce qu'on demande au serveur de ne plus prendre en compte.
public enum DeletionTarget: Hashable, Sendable {
    case conversations([Int])
    /// `startMs` : le `start_ms` du bloc, exactement tel que reçu du serveur.
    case block(date: String, startMs: Int)

    /// Corps JSON de `POST /bracelet/api/delete`.
    public func body() throws -> Data {
        let object: [String: Any]
        switch self {
        case .conversations(let ids): object = ["conversation_ids": ids]
        case .block(let date, let startMs): object = ["date": date, "block_start_ms": startMs]
        }
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    /// Identité d'une carte, la même d'un rafraîchissement à l'autre.
    public var key: String {
        switch self {
        case .conversations(let ids): return "c" + ids.map(String.init).joined(separator: ",")
        case .block(_, let startMs): return "b\(startMs)"
        }
    }

    /// Nombre d'éléments supprimés annoncé par le serveur. Seul un 200 avec `{"deleted": n}` vaut suppression.
    public static func deletedCount(status: Int, data: Data) throws -> Int {
        struct Reply: Decodable { let deleted: Int }
        guard status == 200 else { throw DeletionFailure.status(status) }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw DeletionFailure.badReply }
        return reply.deleted
    }
}

public enum DeletionFailure: LocalizedError, Equatable {
    /// Pas de réponse : on ne sait pas si le serveur a supprimé.
    case network
    case status(Int)
    case badReply

    public var errorDescription: String? {
        switch self {
        case .network: return "Deletion not confirmed (network)."
        case .status(401), .status(403): return "Failed: the server rejects the key."
        case .status(429): return "Failed: server busy, try again later."
        case .status(let code): return "Failed: server response (code \(code))."
        case .badReply: return "Failed: unreadable server response."
        }
    }
}

/// Ce qui doit disparaître de l'écran une fois la suppression confirmée.
public struct Removal: Equatable, Sendable {
    public private(set) var conversationIDs: Set<Int> = []
    public private(set) var blockStarts: Set<Int> = []

    public init() {}

    /// `blocks` : les blocs affichés. Supprimer un bloc retire aussi ses conversations.
    public init(_ target: DeletionTarget, blocks: [(startMs: Int, conversationIDs: [Int])]) {
        switch target {
        case .conversations(let ids):
            conversationIDs = Set(ids)
        case .block(_, let startMs):
            blockStarts = [startMs]
            conversationIDs = Set(blocks.filter { $0.startMs == startMs }.flatMap(\.conversationIDs))
        }
    }

    public mutating func formUnion(_ other: Removal) {
        conversationIDs.formUnion(other.conversationIDs)
        blockStarts.formUnion(other.blockStarts)
    }

    public func hides(conversationID: Int?) -> Bool { conversationID.map(conversationIDs.contains) ?? false }
    public func hides(blockStartMs: Int?) -> Bool { blockStartMs.map(blockStarts.contains) ?? false }
}

/// Les suppressions en cours, et les réponses de « Day » devenues douteuses à cause d'elles : une journée
/// demandée avant ou pendant une suppression pourrait faire réapparaître la carte, ou la retirer avant que
/// le serveur ait confirmé.
public struct DeletionTracker: Equatable, Sendable {
    public private(set) var pending: Set<String> = []
    private var revision = 0

    public init() {}

    public func isPending(_ key: String) -> Bool { pending.contains(key) }

    /// `false` si cette carte est déjà en cours de suppression.
    public mutating func begin(_ key: String) -> Bool {
        guard pending.insert(key).inserted else { return false }
        revision += 1
        return true
    }

    /// Réussite comme échec.
    public mutating func finish(_ key: String) {
        if pending.remove(key) != nil { revision += 1 }
    }

    /// À prendre avant de demander la journée.
    public func ticket() -> Int { revision }

    /// La réponse demandée avec ce ticket peut-elle remplacer la journée affichée ?
    public func accepts(_ ticket: Int) -> Bool { pending.isEmpty && ticket == revision }
}

/// Glisser une carte vers la gauche la supprime : pas de bouton ni de confirmation.
public enum SwipeReveal {
    /// Distance à atteindre au lâcher pour supprimer.
    public static let deleteDistance: Double = 110
    /// Un geste vif suffit à partir de cette distance.
    public static let flickDistance: Double = 60
    public static let flickVelocity: Double = 900

    /// Le geste n'est pris que s'il est nettement horizontal et vers la gauche. Sinon il reste au défilement
    /// et au retour depuis le bord.
    public static func shouldBegin(velocityX: Double, velocityY: Double) -> Bool {
        velocityX < 0 && -velocityX > abs(velocityY) * 1.5
    }

    /// La carte suit le doigt vers la gauche seulement.
    public static func offset(translation: Double) -> Double { min(translation, 0) }

    /// Au lâcher. Revenir vers la droite avant de lâcher annule.
    public static func deletes(offset: Double, velocityX: Double) -> Bool {
        if velocityX > 300 { return false }
        return offset <= -deleteDistance || (offset <= -flickDistance && velocityX <= -flickVelocity)
    }
}
