import Foundation

/// Case « M » d'Ask : un simple envoi au serveur, sans suivi. La seule chose retenue est l'identifiant du
/// dernier envoi non confirmé, pour que renvoyer le même texte ne crée pas de doublon si le serveur
/// l'avait en fait reçu.
public struct MusePendingSend {
    public static let maximumLength = 2000

    private struct Pending: Codable {
        let clientID: String
        let request: String
    }

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "musePendingSend") {
        self.defaults = defaults
        self.key = key
    }

    /// Le texte tel qu'il partira : seuls les blancs du début et de la fin sont retirés.
    public static func request(from draft: String) -> String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compté en points de code, comme le fait un serveur ; jamais plus permissif que le compte en caractères.
    public static func isSendable(_ request: String) -> Bool {
        (1...maximumLength).contains(request.unicodeScalars.count)
    }

    /// À appeler avant le POST : le même identifiant tant que le texte n'a pas changé, sinon un nouveau.
    public func clientID(for request: String) -> String {
        // Comparaison octet par octet : `==` sur String tient pour égaux des textes encodés différemment.
        if let pending, pending.request.utf8.elementsEqual(request.utf8) { return pending.clientID }
        let new = Pending(clientID: UUID().uuidString.lowercased(), request: request)
        defaults.set(try? JSONEncoder().encode(new), forKey: key)
        return new.clientID
    }

    /// Le serveur a confirmé la réception (202) : le prochain envoi, même identique, est une nouvelle demande.
    public func confirm(_ clientID: String) {
        if pending?.clientID == clientID { defaults.removeObject(forKey: key) }
    }

    private var pending: Pending? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Pending.self, from: $0) }
    }
}
