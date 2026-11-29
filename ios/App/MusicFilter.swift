import AVFoundation
import BraceletCore
import Foundation

/// Musique Spotify sur une enceinte : le son capté pendant ce temps est supprimé ici, avant tout envoi.
/// La sortie audio est relevée à chaque réveil par le bracelet ; Spotify est vu par le serveur.
@MainActor
final class MusicFilter: ObservableObject {
    enum Decision {
        /// Envoyer ce fichier.
        case send
        /// Pas encore de réponse sûre : plus tard.
        case wait
        /// Serveur injoignable : inutile d'essayer les suivants.
        case offline
        /// Une partie a été supprimée ; le fichier a été remplacé par ce qui reste (peut-être rien).
        case removed
    }

    struct Output: Equatable {
        var name: String
        var kind: AudioOutput
    }

    private enum Keys {
        static let enabled = "musicFilter.enabled"
        static let since = "musicFilter.since"
        static let marks = "musicFilter.marks"
        static let devices = "musicFilter.devices"
    }

    private static let url = ServerConfig.url("music").absoluteString
    /// Au-delà de ce délai après la fin du fichier, on n'attend plus le relevé Spotify : seul le confirmé est supprimé.
    private static let waitMs = 180_000

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            // Ce qui a été enregistré filtre coupé n'est jamais supprimé après coup.
            if enabled && !oldValue { defaults.set(Self.now, forKey: Keys.since) }
        }
    }
    @Published private(set) var current = Output(name: "", kind: .unknown)
    @Published private(set) var bluetoothDevices: [String]
    @Published private(set) var marks: [String: AudioOutput.Mark]
    @Published private(set) var removals = RemovalLog()
    /// Les conditions à l'instant, tenues à jour tant qu'un écran les regarde (`watch`).
    @Published private(set) var live: MusicCut.Conditions?

    private let defaults = UserDefaults.standard
    private let key = (Bundle.main.object(forInfoDictionaryKey: "BraceletReadToken") as? String) ?? ""
    private var route = RouteLog()
    private var lastSample = -TimeInterval.infinity
    private var observer: NSObjectProtocol?

    private static var now: Int { Int(Date().timeIntervalSince1970 * 1000) }

    init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false  // it deletes audio for good: opt in
        if defaults.object(forKey: Keys.since) == nil { defaults.set(Self.now, forKey: Keys.since) }
        bluetoothDevices = defaults.stringArray(forKey: Keys.devices) ?? []
        marks = (defaults.dictionary(forKey: Keys.marks) as? [String: String] ?? [:])
            .compactMapValues(AudioOutput.Mark.init(rawValue:))
        route = Self.load("route.json") ?? RouteLog()
        removals = Self.load("removals.json") ?? RemovalLog()
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample(force: true) }
        }
        sample(force: true)
    }

    func mark(_ device: String, _ value: AudioOutput.Mark?) {
        marks[device] = value
        defaults.set(marks.mapValues(\.rawValue), forKey: Keys.marks)
        sample(force: true)
    }

    // MARK: - Sortie audio

    private static func portType(_ port: AVAudioSession.Port) -> String {
        switch port {
        case .builtInSpeaker: return "Speaker"
        case .builtInReceiver: return "Receiver"
        case .headphones: return "Headphones"
        case .airPlay: return "AirPlay"
        case .carAudio: return "CarAudio"
        case .HDMI: return "HDMIOutput"
        case .bluetoothA2DP: return "BluetoothA2DPOutput"
        case .bluetoothLE: return "BluetoothLE"
        case .bluetoothHFP: return "BluetoothHFP"
        default: return port.rawValue
        }
    }

    /// Un relevé toutes les 5 s au plus, sauf changement signalé par iOS.
    func sample(force: Bool = false) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard force || uptime - lastSample >= 5 else { return }
        lastSample = uptime
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        for output in outputs {
            let name = output.portName
            if AudioOutput.isBluetooth(portType: Self.portType(output.portType)), !bluetoothDevices.contains(name) {
                bluetoothDevices.append(name)
                defaults.set(bluetoothDevices, forKey: Keys.devices)
            }
        }
        let kind = AudioOutput.combined(outputs.map {
            AudioOutput.classify(portType: Self.portType($0.portType), name: $0.portName, marks: marks)
        })
        let value = Output(name: outputs.map(\.portName).joined(separator: ", "), kind: kind)
        if value != current { current = value }
        route.record(kind, name: value.name, at: Self.now)
        Self.save(route, "route.json")
    }

    // MARK: - En direct

    /// Le son capté en ce moment sera supprimé.
    var deletingNow: Bool {
        #if DEBUG
        if DebugOptions.has("-speakerMusic") { return true }
        #endif
        return live?.deletes == true
    }

    /// Tient `live` à jour jusqu'à l'annulation de la tâche : le serveur chaque seconde, et ce que l'iPhone sait
    /// lui-même (une autre app joue-t-elle du son ?) deux fois par seconde.
    func watch() async {
        live = nil  // un état ancien n'est jamais présenté comme actuel
        var report: MusicReport?
        var asked = -TimeInterval.infinity
        var wasPlaying = false
        while !Task.isCancelled {
            let playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
            let uptime = ProcessInfo.processInfo.systemUptime
            // Un début ou une fin de son sur l'iPhone : on redemande tout de suite.
            if uptime - asked >= 1 || playing != wasPlaying {
                asked = uptime
                report = await spotifyNow()
                if Task.isCancelled { break }
            }
            wasPlaying = playing
            sample()
            let found = MusicCut.conditions(report, filterOn: enabled, output: current.kind, now: Self.now,
                                            phoneAudio: AVAudioSession.sharedInstance().isOtherAudioPlaying)
            if found != live { live = found }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func spotifyNow() async -> MusicReport? {
        let now = Self.now
        guard !key.isEmpty, case let (body?, 200) = await fetch(from: now - 60_000, to: now + 1000) else { return nil }
        return try? JSONDecoder().decode(MusicReport.self, from: body)
    }

    /// (corps, code HTTP) ; code nul si le serveur est injoignable.
    private func fetch(from: Int, to: Int) async -> (Data?, Int) {
        guard let url = URL(string: "\(Self.url)?from=\(from)&to=\(to)") else { return (nil, 0) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (body, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return (nil, 0) }
        return (body, status)
    }

    // MARK: - Avant l'envoi

    func check(_ segment: URL) async -> Decision {
        guard enabled, !MusicMarker.isChecked(segment) else { return .send }
        guard let data = try? Data(contentsOf: segment), let contents = try? SegmentReader.parse(data) else { return .send }
        let start = Int(contents.startDate.timeIntervalSince1970 * 1000)
        guard start >= defaults.integer(forKey: Keys.since) else { return .send }
        let end = start + Int(contents.lastOffsetMs) + 20
        let keep = {
            MusicMarker.markChecked(segment, protection: RecordingStore.protection)
            return Decision.send
        }
        guard !key.isEmpty else { return .send }
        let (body, status) = await fetch(from: start, to: min(end, start + 7_200_000))
        guard status != 0 else { return .offline }
        guard status == 200, let body, let report = try? JSONDecoder().decode(MusicReport.self, from: body) else {
            // Le filtre ne doit pas bloquer l'envoi indéfiniment : dans le doute, on garde.
            return status == 404 || Self.now - end > 3_600_000 ? keep() : .wait
        }
        if (report.seen_ms ?? 0) < end && Self.now - end < Self.waitMs { return .wait }
        sample()
        let cuts = MusicCut.intervals(report, phoneOnSpeaker: route.externalSpeaker)
        guard !cuts.isEmpty else { return keep() }
        // Le fichier a pu disparaître ou le filtre être coupé pendant la requête.
        guard enabled, FileManager.default.fileExists(atPath: segment.path) else { return .wait }
        do {
            guard let result = try SegmentTrim.cut(data, removing: cuts) else { return keep() }
            for part in try SegmentTrim.replace(segment, with: result, protection: RecordingStore.protection) {
                try? RecordingStore.excludeFromBackup(part)
            }
            removals.record(atMs: start, seconds: Double(result.removedFrames) * BraceletProtocol.frameDurationSeconds,
                            cause: MusicCut.cause(report, route: route, from: start, to: end))
            Self.save(removals, "removals.json")
            return .removed
        } catch {
            NSLog("mnemo music filter: %@", String(describing: error))
            return .wait
        }
    }

    // MARK: - Fichiers

    private static func file(_ name: String) -> URL? {
        guard let folder = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true) else { return nil }
        return folder.appendingPathComponent("music-" + name)
    }

    private static func load<T: Decodable>(_ name: String) -> T? {
        guard let url = file(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func save<T: Encodable>(_ value: T, _ name: String) {
        guard let url = file(name), let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
