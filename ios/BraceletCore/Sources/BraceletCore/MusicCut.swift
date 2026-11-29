import Foundation

/// Musique sur une enceinte : le son du bracelet capté pendant ce temps est supprimé sur l'iPhone et n'est
/// jamais envoyé. La suppression est définitive : au moindre doute, on garde.

/// Intervalle en millisecondes Unix, fin exclue.
public struct MsInterval: Equatable, Codable {
    public var start: Int
    public var end: Int
    public init(_ start: Int, _ end: Int) { self.start = start; self.end = end }
}

public enum AudioOutput: String, Codable {
    case headphones, phoneSpeaker, externalSpeaker, unknown

    public enum Mark: String, Codable { case speaker, headphones }

    /// `portType` : valeur brute d'`AVAudioSession.Port`. `marks` : exceptions choisies par l'utilisateur.
    /// Règle voulue : tout ce qui n'est ni l'iPhone lui-même ni des AirPods est une enceinte.
    public static func classify(portType: String, name: String, marks: [String: Mark] = [:]) -> AudioOutput {
        switch portType {
        case "": return .unknown
        case "Speaker", "Receiver": return .phoneSpeaker
        default:
            if name.lowercased().contains("airpods") || marks[name] == .headphones { return .headphones }
            return .externalSpeaker
        }
    }

    public static func isBluetooth(portType: String) -> Bool { portType.hasPrefix("Bluetooth") }

    /// Plusieurs sorties : « enceinte » seulement si toutes le sont.
    public static func combined(_ outputs: [AudioOutput]) -> AudioOutput {
        if outputs.contains(.headphones) { return .headphones }
        guard let first = outputs.first, outputs.allSatisfy({ $0 == first }) else { return .unknown }
        return first
    }
}

/// Historique de la sortie audio, en périodes pendant lesquelles les relevés successifs concordent.
public struct RouteLog: Equatable, Codable {
    public struct Run: Equatable, Codable {
        public var from: Int
        public var to: Int
        public var output: AudioOutput
        public var name: String? = nil
    }
    /// Au-delà de cet écart entre deux relevés, rien n'est affirmé sur ce qui s'est passé entre eux.
    public static let maxGapMs = 30_000
    public static let keepMs = 14 * 86_400_000
    public private(set) var runs: [Run] = []
    public init() {}

    public mutating func record(_ output: AudioOutput, name: String? = nil, at ms: Int) {
        if let last = runs.last, last.output == output, last.name == name, ms >= last.to, ms - last.to <= Self.maxGapMs {
            runs[runs.count - 1].to = ms
        } else {
            runs.append(Run(from: ms, to: ms, output: output, name: name))
        }
        runs.removeAll { $0.to < ms - Self.keepMs }
    }

    public var externalSpeaker: [MsInterval] {
        runs.filter { $0.output == .externalSpeaker && $0.to > $0.from }.map { MsInterval($0.from, $0.to) }
    }
}

/// Ce que le serveur sait de Spotify : `GET /bracelet/api/music?from=…&to=…`.
public struct MusicReport: Equatable, Decodable {
    public struct Span: Equatable, Decodable {
        public var start_ms: Int
        public var end_ms: Int
        public var device_type: String?
        public init(start_ms: Int, end_ms: Int, device_type: String?) {
            self.start_ms = start_ms; self.end_ms = end_ms; self.device_type = device_type
        }
    }
    /// Heure du dernier relevé Spotify.
    public var seen_ms: Int?
    public var spans: [Span]
    public init(seen_ms: Int?, spans: [Span]) { self.seen_ms = seen_ms; self.spans = spans }
}

/// Trace des suppressions : quand, combien, sur quelle sortie. Ni son ni texte.
public struct RemovalLog: Equatable, Codable {
    public struct Entry: Equatable, Codable, Identifiable {
        public var atMs: Int
        public var seconds: Double
        public var cause: String
        public var id: Int { atMs }
    }
    public static let limit = 500
    /// Du plus récent au plus ancien.
    public private(set) var entries: [Entry] = []
    public private(set) var totalSeconds = 0.0
    public init() {}

    public mutating func record(atMs: Int, seconds: Double, cause: String) {
        entries.insert(Entry(atMs: atMs, seconds: seconds, cause: cause), at: 0)
        entries.sort { $0.atMs > $1.atMs }
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        totalSeconds += seconds
    }
}

public enum MusicCut {
    /// Tout appareil Spotify autre qu'un téléphone est une enceinte à lui seul (les AirPods sont déjà écartés par
    /// le serveur). Pour le téléphone, c'est sa sortie audio qui décide. Type inconnu : gardé.
    static func isSpeakerDevice(_ type: String?) -> Bool {
        let type = (type ?? "").lowercased()
        return !type.isEmpty && type != "smartphone"
    }
    public static let marginMs = 1000
    static let joinMs = 1500

    /// Les conditions, à l'instant présent. Le son n'est supprimé que si les trois sont réunies.
    public struct Conditions: Equatable {
        public var filterOn: Bool
        /// `nil` : le serveur n'a pas de relevé récent de Spotify.
        public var playing: Bool?
        /// Type d'appareil annoncé par Spotify, pendant la lecture.
        public var device: String?
        public var onSpeaker: Bool
        public var deletes: Bool { filterOn && playing == true && onSpeaker }
    }

    static let freshMs = 20_000

    /// `phoneAudio` : l'iPhone dit qu'une autre app joue du son. Il le sait tout de suite : si Spotify était sur le
    /// téléphone et que ce n'est plus le cas, la lecture est finie avant même le relevé suivant du serveur.
    public static func conditions(_ report: MusicReport?, filterOn: Bool, output: AudioOutput, now: Int,
                                  phoneAudio: Bool = true) -> Conditions {
        guard let report, let seen = report.seen_ms, now - seen <= freshMs else {
            return Conditions(filterOn: filterOn, playing: nil, device: nil, onSpeaker: false)
        }
        guard let span = report.spans.filter({ $0.end_ms >= seen - 1000 }).max(by: { $0.end_ms < $1.end_ms }) else {
            return Conditions(filterOn: filterOn, playing: false, device: nil, onSpeaker: false)
        }
        let type = (span.device_type ?? "").lowercased()
        if type == "smartphone" && !phoneAudio {
            return Conditions(filterOn: filterOn, playing: false, device: nil, onSpeaker: false)
        }
        let speaker = isSpeakerDevice(type) || (type == "smartphone" && output == .externalSpeaker)
        return Conditions(filterOn: filterOn, playing: true, device: span.device_type, onSpeaker: speaker)
    }

    /// Pourquoi ce son a été supprimé, en mots affichables.
    public static func cause(_ report: MusicReport, route: RouteLog, from: Int, to: Int) -> String {
        let spans = report.spans.filter { $0.end_ms > from && $0.start_ms < to }
        if let type = spans.compactMap(\.device_type).first(where: { isSpeakerDevice($0) }) {
            return "Spotify device: \(type)"
        }
        let names = route.runs.filter { $0.output == .externalSpeaker && $0.to > from && $0.from < to }.compactMap(\.name)
        return "iPhone output: \(Set(names).sorted().joined(separator: ", "))"
    }

    /// Les moments à supprimer : musique confirmée ET sortie sur une enceinte. Chaque période est raccourcie
    /// d'une seconde à chaque bord, pour ne pas couper une parole au début ou à la fin d'une pause.
    public static func intervals(_ report: MusicReport, phoneOnSpeaker: [MsInterval]) -> [MsInterval] {
        var found: [MsInterval] = []
        for span in report.spans where span.end_ms > span.start_ms {
            let type = (span.device_type ?? "").lowercased()
            if isSpeakerDevice(type) {
                found.append(MsInterval(span.start_ms, span.end_ms))
            } else if type == "smartphone" {
                for route in phoneOnSpeaker {
                    let a = max(span.start_ms, route.start), b = min(span.end_ms, route.end)
                    if b > a { found.append(MsInterval(a, b)) }
                }
            }
        }
        var merged: [MsInterval] = []
        for i in found.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, i.start - last.end <= joinMs {
                merged[merged.count - 1].end = max(last.end, i.end)
            } else {
                merged.append(i)
            }
        }
        return merged.map { MsInterval($0.start + marginMs, $0.end - marginMs) }.filter { $0.end > $0.start }
    }
}

public enum SegmentTrim {
    public struct Result: Equatable {
        /// Fichiers `.bseg` complets, chacun avec sa propre heure de début.
        public var parts: [(start: Date, data: Data)]
        public var removedFrames: Int
        public static func == (a: Result, b: Result) -> Bool {
            a.removedFrames == b.removedFrames && a.parts.map(\.data) == b.parts.map(\.data)
        }
    }

    /// `nil` : aucune trame concernée, le fichier reste tel quel.
    public static func cut(_ data: Data, removing cuts: [MsInterval]) throws -> Result? {
        let b = [UInt8](data)
        guard b.count >= 16, Array(b[0..<4]) == Array("BRAS".utf8), b[4] == 1 else { throw SegmentError.badHeader }
        func le(_ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }
        let origin = Int(le(8, 8))
        var parts: [(start: Date, data: Data)] = []
        var current = Data(), currentStart = 0, removed = 0, i = 16
        func close() {
            if !current.isEmpty {
                var file = Data(b[0..<8])
                file.appendLE(UInt64(currentStart))
                file.append(current)
                parts.append((Date(timeIntervalSince1970: Double(currentStart) / 1000), file))
            }
            current = Data()
        }
        while i + 7 <= b.count {
            let length = Int(le(i + 1, 2))
            let end = i + 7 + length
            guard end <= b.count else { break }  // fin tronquée
            let time = origin + Int(le(i + 3, 4))
            let isFrame = b[i] == SegmentRecordType.opusFrame.rawValue
            if cuts.contains(where: { time >= $0.start && time < $0.end }) {
                if isFrame { removed += 1; close() }
            } else if isFrame || !current.isEmpty || b[i] == SegmentRecordType.sequenceGap.rawValue {
                // Un repère de reconnexion ne vaut que pour le tout début du fichier d'origine.
                if isFrame && current.isEmpty { currentStart = time }
                if isFrame || !current.isEmpty {
                    current.append(b[i])
                    current.appendLE(UInt16(length))
                    current.appendLE(UInt32(clamping: time - currentStart))
                    current.append(contentsOf: b[(i + 7)..<end])
                }
            }
            i = end
        }
        close()
        return removed == 0 ? nil : Result(parts: parts, removedFrames: removed)
    }

    /// Remplace un segment par ses parties gardées (aucune : il disparaît). Les parties sont d'abord écrites sous
    /// un nom provisoire, que l'envoi ignore ; l'original n'est supprimé qu'une fois toutes en place.
    @discardableResult
    public static func replace(_ url: URL, with result: Result, protection: FileProtectionType? = nil) throws -> [URL] {
        let directory = url.deletingLastPathComponent()
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        var written: [URL] = []
        for part in result.parts {
            let base = "rec_" + SegmentWriter.stamp(part.start)
            var target = directory.appendingPathComponent(base).appendingPathExtension(SegmentWriter.fileExtension)
            var n = 1
            while FileManager.default.fileExists(atPath: target.path) {
                target = directory.appendingPathComponent("\(base)_\(n)").appendingPathExtension(SegmentWriter.fileExtension)
                n += 1
            }
            let temporary = target.appendingPathExtension("tmp")
            try? FileManager.default.removeItem(at: temporary)
            guard FileManager.default.createFile(atPath: temporary.path, contents: part.data, attributes: attributes) else {
                throw CocoaError(.fileWriteUnknown)
            }
            // Marqué avant d'apparaître : une partie gardée n'est pas réexaminée.
            MusicMarker.markChecked(target, protection: protection)
            try FileManager.default.moveItem(at: temporary, to: target)
            written.append(target)
        }
        try FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: MusicMarker.url(for: url))
        return written
    }
}

/// Segment déjà passé par le filtre musique.
public enum MusicMarker {
    public static func url(for segment: URL) -> URL { segment.appendingPathExtension("checked") }
    public static func isChecked(_ segment: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(for: segment).path)
    }
    public static func markChecked(_ segment: URL, protection: FileProtectionType? = nil) {
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        FileManager.default.createFile(atPath: url(for: segment).path, contents: Data(), attributes: attributes)
    }
}
