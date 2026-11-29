import Foundation

/// Case « Web » d'Ask.
public enum AskWeb {
    /// Au-delà des ~200 s qu'une question avec recherche web peut prendre.
    public static let timeout: TimeInterval = 220

    /// Corps de POST /bracelet/api/ask. Sans la case, la clé « web » n'est pas envoyée.
    public static func body(question: String, web: Bool) throws -> Data {
        var object: [String: Any] = ["question": question]
        if web { object["web"] = true }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private static let mark = "[web] "

    /// Le texte sans sa marque si la source vient du web, nil sinon.
    public static func sourceText(_ text: String) -> String? {
        text.hasPrefix(mark) ? String(text.dropFirst(mark.count)) : nil
    }
}
