import Foundation
import BraceletCore

enum ExportKind: String { case wav, ogg }

/// Copies lisibles, créées à la demande dans un dossier temporaire (jamais sauvegardé)
/// et supprimées au lancement, à la fermeture de la fiche et à chaque suppression.
enum AudioExports {
    private static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
    }

    static func make(from segment: URL, kind: ExportKind) throws -> URL {
        let contents = try SegmentReader.read(segment)
        let data: Data
        switch kind {
        case .ogg: data = OggOpusWriter.data(packets: contents.frames)
        case .wav: data = WAVWriter.data(samples: try OpusDecoder.decodePCM16(packets: contents.frames))
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(segment.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(kind.rawValue)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try RecordingStore.excludeFromBackup(url)
        return url
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}
