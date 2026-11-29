import Foundation

public enum RetentionPolicy {
    /// `days == 0` signifie conservation illimitée.
    public static func isExpired(modified: Date, now: Date, days: Int) -> Bool {
        days > 0 && now.timeIntervalSince(modified) > Double(days) * 86400
    }
}

/// Dossier des segments : exclu de la sauvegarde, avec protection des données.
public struct RecordingStore {
    public let directory: URL
    /// Les fichiers restent lisibles écran verrouillé (après le premier déverrouillage) : nécessaire pour les envoyer
    /// au serveur pendant que l'iPhone est dans la poche.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: Self.protection])
        try FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: directory.path)
        try Self.excludeFromBackup(directory)
    }

    public static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Du plus récent au plus ancien (le nom contient l'horodatage de début).
    public func segmentURLs() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == SegmentWriter.fileExtension }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public func delete(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: UploadMarker.url(for: url))
        try? FileManager.default.removeItem(at: MusicMarker.url(for: url))
    }

    /// La date de modification (dernière écriture) fait foi. Un fichier NON confirmé par le serveur n'est jamais purgé.
    @discardableResult
    public func purge(retentionDays: Int, now: Date = Date(), keeping active: URL? = nil) throws -> Int {
        var removed = 0
        for url in try segmentURLs() where url.lastPathComponent != active?.lastPathComponent && UploadMarker.isSent(url) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let modified = attributes[.modificationDate] as? Date,
                  RetentionPolicy.isExpired(modified: modified, now: now, days: retentionDays) else { continue }
            try delete(url)
            removed += 1
        }
        return removed
    }
}
