import Foundation

/// Un segment n'est marqué « envoyé » qu'après confirmation du serveur (SHA-256 identique).
public enum UploadMarker {
    public static func url(for segment: URL) -> URL { segment.appendingPathExtension("sent") }
    public static func isSent(_ segment: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(for: segment).path)
    }
    public static func markSent(_ segment: URL, protection: FileProtectionType? = nil) {
        guard FileManager.default.fileExists(atPath: segment.path) else { return }
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        FileManager.default.createFile(atPath: url(for: segment).path, contents: Data(), attributes: attributes)
    }
}
