import CoreBluetooth
import BraceletCore
import SwiftUI
import UIKit

enum RecordingIntent: String {
    case stopped, recording, paused
}

enum LinkState: Equatable {
    case bluetoothUnavailable(String)
    case idle
    case scanning
    case connecting
    case discovering
    case ready
    case incompatible(String)
}

struct DiscoveredBracelet: Identifiable {
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int?
    var id: UUID { peripheral.identifier }
}

struct SoundSample: Identifiable {
    let id = UUID()
    let time: Date
    let sound: SoundLevel
    let open: Bool
}

/// Tout s'exécute sur le fil principal (CBCentralManager créé avec `queue: .main`).
@MainActor
final class BraceletManager: NSObject, ObservableObject {
    private enum Keys {
        static let device = "braceletIdentifier"
        static let intent = "recordingIntent"
        static let retention = "retentionDays"
        static let segment = "segmentMinutes"
        static let skipSilence = "skipSilence"
        static let margin = "gateMarginDecibels3"
        static let minimum = "gateMinimumTenths"
        static let useFixed = "gateUseFixed"
        static let fixed = "gateFixedDecibels"
        static let session = "currentSession"
        static let cuts = "sessionCuts"
    }

    private static let audioService = CBUUID(string: BraceletProtocol.serviceUUID)
    private static let audioData = CBUUID(string: BraceletProtocol.audioUUID)
    private static let control = CBUUID(string: BraceletProtocol.controlUUID)
    private static let linkSettings = CBUUID(string: BraceletProtocol.linkUUID)
    private var linkCharacteristic: CBCharacteristic?
    @Published private(set) var radioSettings: String?
    private static let batteryService = CBUUID(string: BraceletProtocol.batteryServiceUUID)
    private static let batteryLevel = CBUUID(string: BraceletProtocol.batteryLevelUUID)

    @Published private(set) var link: LinkState = .idle
    @Published private(set) var intent: RecordingIntent = .stopped
    @Published private(set) var discovered: [DiscoveredBracelet] = []
    @Published private(set) var stats = SessionStats()
    @Published private(set) var disconnections = 0
    @Published private(set) var receivingAudio = false
    /// État annoncé par le bracelet.
    @Published private(set) var boardRecording = false
    @Published private(set) var boardBacklog = 0
    @Published private(set) var boardFull = false
    /// Estimation en % d'après la tension ; nil si inconnue (déconnecté ou alimenté par USB).
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var usbPowered = false
    @Published private(set) var charging = false
    /// Réglage voulu : le bracelet n'envoie pas les silences.
    @Published var skipSilence: Bool {
        didSet {
            UserDefaults.standard.set(skipSilence, forKey: Keys.skipSilence)
            send(.setGate, session: skipSilence ? 1 : 0)
        }
    }
    /// Marge d'ouverture du seuil au-dessus du bruit ambiant, en dB (petit = plus sensible).
    @Published var gateMargin: Int {
        didSet { UserDefaults.standard.set(gateMargin, forKey: Keys.margin) }
    }
    /// Un son plus court que cela (dixièmes de seconde) n'est pas envoyé.
    @Published var minimumTenths: Int {
        didSet { UserDefaults.standard.set(minimumTenths, forKey: Keys.minimum) }
    }
    /// Seuil fixe (dB approximatifs, 20 à 80) à la place du seuil adaptatif, pour comparer les deux.
    @Published var useFixedThreshold: Bool {
        didSet { UserDefaults.standard.set(useFixedThreshold, forKey: Keys.useFixed) }
    }
    @Published var fixedDecibels: Int {
        didSet { UserDefaults.standard.set(fixedDecibels, forKey: Keys.fixed) }
    }
    @Published private(set) var boardGating = false
    @Published private(set) var gateOpen = false
    /// Mesures en direct, seulement pendant que l'écran « Sound level » est ouvert.
    @Published private(set) var soundHistory: [SoundSample] = []
    private var viewingLevel = false
    /// Écrans qui affichent les mesures en ce moment (Settings et Sound level).
    private var levelViewers: Set<String> = []
    /// Trames écoutées par session (silences compris), et ce que le serveur a déjà confirmé.
    private var listened: [String: Int] = (UserDefaults.standard.dictionary(forKey: "listenedFrames") as? [String: Int]) ?? [:]
    private var reported: [String: Int] = (UserDefaults.standard.dictionary(forKey: "reportedFrames") as? [String: Int]) ?? [:]
    private var lastGateUptime: TimeInterval = -.infinity
    private var batteryReading: Int?
    /// Cycles de la batterie, gardés sur l'iPhone.
    @Published private(set) var batteryLog = BatteryHistoryFile.load()
    /// Vrai dès qu'un message du bracelet a dit s'il est sur USB ; sans cela, la mesure n'est pas enregistrée.
    private var powerKnown = false
    private var unpluggedAt = Date.distantPast
    /// Vitesse de réception, en multiple du temps réel.
    @Published private(set) var speed = 0.0
    @Published private(set) var bestCatchUp = 0.0
    @Published private(set) var mtu = 0
    @Published private(set) var knownDevice: UUID?
    @Published private(set) var recordingsRevision = 0
    @Published private(set) var activeSegment: URL?
    @Published var notificationsDenied = false
    @Published var message: String?
    @Published var retentionDays: Int {
        didSet { UserDefaults.standard.set(retentionDays, forKey: Keys.retention) }
    }
    @Published var segmentMinutes: Int {
        didSet {
            UserDefaults.standard.set(segmentMinutes, forKey: Keys.segment)
            session?.segmentDuration = Double(segmentMinutes) * 60
        }
    }

    let store: RecordingStore?
    let uploader = Uploader()
    let musicFilter = MusicFilter()
    private var ticks = 0
    private var lastPeriodic: TimeInterval = -.infinity
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audioCharacteristic: CBCharacteristic?
    private var session: CaptureSession?
    private var lastAudioUptime: TimeInterval = -.infinity
    private var controlCharacteristic: CBCharacteristic?
    private var currentSession: UInt32 = 0
    /// Le bracelet a confirmé enregistrer la session courante.
    private var sessionConfirmed = false
    private var lastCommandUptime: TimeInterval = -.infinity
    private var lastAckUptime: TimeInterval = -.infinity
    private var sentAck: Acknowledgement?
    /// Après un relancement de l'app : ne reprendre que si le bracelet enregistre encore cette session.
    private var verifyAfterLaunch = false
    private var speedWindow: (start: TimeInterval, frames: Int) = (0, 0)
    private var intentBeforeLaunch: RecordingIntent = .stopped
    private var restored = false
    private var launchResolved = false
    private var timer: Timer?

    override init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [Keys.retention: 7, Keys.segment: 1, Keys.skipSilence: true])
        skipSilence = defaults.bool(forKey: Keys.skipSilence)
        defaults.register(defaults: [Keys.margin: 5, Keys.minimum: 20])
        gateMargin = min(max(defaults.integer(forKey: Keys.margin), 1), 40)
        minimumTenths = min(max(defaults.integer(forKey: Keys.minimum), 0), 60)
        defaults.register(defaults: [Keys.fixed: 50])
        useFixedThreshold = defaults.bool(forKey: Keys.useFixed)
        fixedDecibels = min(max(defaults.integer(forKey: Keys.fixed), 20), 80)
        retentionDays = defaults.integer(forKey: Keys.retention)
        segmentMinutes = defaults.integer(forKey: Keys.segment)
        knownDevice = defaults.string(forKey: Keys.device).flatMap(UUID.init(uuidString:))
        // L'intention précédente n'est reprise QUE si le système restaure l'état Bluetooth (voir willRestoreState).
        intentBeforeLaunch = RecordingIntent(rawValue: defaults.string(forKey: Keys.intent) ?? "") ?? .stopped

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        store = try? RecordingStore(directory: support.appendingPathComponent("Recordings", isDirectory: true))
        super.init()
        if store == nil { message = "Impossible de créer le dossier d'enregistrement." }
        AudioExports.removeAll()
        currentSession = UInt32(clamping: defaults.integer(forKey: Keys.session))
        session = makeSession()
        let saved = defaults.dictionary(forKey: Keys.cuts) as? [String: Double] ?? [:]
        for (key, value) in saved {
            if let id = UInt32(key) { session?.cuts[id] = Date(timeIntervalSince1970: value) }
        }
        uploader.musicFilter = musicFilter
        uploader.closedSegments = { [weak self] in
            guard let self else { return [] }
            let all = (try? self.store?.segmentURLs()) ?? []
            return all.filter { $0.lastPathComponent != self.activeSegment?.lastPathComponent }
        }
        purge()
        uploader.sweep()

        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "Bracelet.central"])
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var isConnectedAndReady: Bool { link == .ready }

    // MARK: - Commandes de l'utilisateur

    func scan() {
        guard central.state == .poweredOn else { return }
        discovered = []
        link = .scanning
        // Déjà connecté au système (par une autre app) : il n'émet alors plus d'annonces.
        for p in central.retrieveConnectedPeripherals(withServices: [Self.audioService]) {
            discovered.append(DiscoveredBracelet(peripheral: p, name: p.name ?? "Sans nom", rssi: nil))
        }
        central.scanForPeripherals(withServices: [Self.audioService])
    }

    func stopScan() {
        central.stopScan()
        if link == .scanning { link = .idle }
    }

    func select(_ item: DiscoveredBracelet) {
        central.stopScan()
        knownDevice = item.id
        UserDefaults.standard.set(item.id.uuidString, forKey: Keys.device)
        connect(item.peripheral)
    }

    func forgetDevice() {
        stopRecording()
        knownDevice = nil
        UserDefaults.standard.removeObject(forKey: Keys.device)
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        resetPeripheral()
        peripheral = nil
        discovered = []
        link = .idle
    }

    func startRecording() {
        guard intent == .stopped, isConnectedAndReady, store != nil, session != nil else { return }
        RecordingNotifier.requestAuthorization()
        message = nil
        disconnections = 0
        bestCatchUp = 0
        session?.resetStats()
        stats = SessionStats()
        beginNewSession()
        setIntent(.recording)
        sendStart()
    }

    func pauseRecording() {
        guard intent == .recording else { return }
        endSession()
        setIntent(.paused)
        RecordingNotifier.clear()
        refresh()
    }

    func resumeRecording() {
        guard intent == .paused else { return }
        beginNewSession()
        setIntent(.recording)
        sendStart()
    }

    func stopRecording() {
        guard intent != .stopped else { return }
        if intent == .recording { endSession() }
        setIntent(.stopped)
        refresh()
        RecordingNotifier.clear()
        purge()
    }

    private var lastLevelCommand: TimeInterval = -.infinity
    private func now2() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Envoyé au relâchement du curseur, et à chaque connexion (le bracelet revient à 8 dB après un redémarrage).
    func sendSensitivity() {
        send(.sensitivity, session: UInt32(gateMargin))
        send(.minimumDuration, session: UInt32(minimumTenths))
        send(.fixedThreshold, session: useFixedThreshold ? UInt32(fixedDecibels) : 0)
    }

    func setViewingLevel(_ wanted: Bool, by viewer: String) {
        if wanted { levelViewers.insert(viewer) } else { levelViewers.remove(viewer) }
        let on = !levelViewers.isEmpty
        guard on != viewingLevel else { return }
        viewingLevel = on
        // En passant d'un écran à l'autre, la courbe est conservée.
        if on, Date().timeIntervalSince(soundHistory.last?.time ?? .distantPast) > 5 { soundHistory = [] }
        sendLevelViewing()
    }

    private func sendLevelViewing() {
        if send(.viewLevel, session: viewingLevel ? 1 : 0) { lastLevelCommand = now2() }
    }

    /// La position de captation avance aussi pendant les silences : c'est le temps d'écoute réel du micro.
    private func noteListening(_ packet: AudioPacket) {
        let position = Int(packet.index) + packet.frames.count
        let age = Date().timeIntervalSince1970 - Double(packet.session)
        guard position > 0, age > -3600, age < 30 * 86400 else { return }
        let key = String(packet.session)
        if position > listened[key] ?? 0 { listened[key] = position }
    }

    private func reportListeningIfNeeded() {
        let oldest = Date().timeIntervalSince1970 - 14 * 86400
        listened = listened.filter { (Double($0.key) ?? 0) > oldest }
        reported = reported.filter { listened[$0.key] != nil }
        UserDefaults.standard.set(listened, forKey: "listenedFrames")
        var changed: [UInt32: Int] = [:]
        for (key, value) in listened where value > reported[key] ?? 0 {
            if let id = UInt32(key) { changed[id] = value }
        }
        uploader.reportListening(changed) { [weak self] confirmed in
            guard let self else { return }
            for (id, value) in confirmed { reported[String(id)] = value }
            UserDefaults.standard.set(reported, forKey: "reportedFrames")
        }
    }

    private func beginNewSession() {
        // Toujours croissant, même après deux appuis dans la même seconde.
        currentSession = max(UInt32(Date().timeIntervalSince1970), currentSession &+ 1)
        UserDefaults.standard.set(Int(currentSession), forKey: Keys.session)
        sessionConfirmed = false
        verifyAfterLaunch = false
    }

    /// Pause ou arrêt : rien de capté après cet instant ne sera gardé, même si le bracelet est hors de portée.
    private func endSession() {
        let now = Date()
        session?.cuts[currentSession] = now
        var saved = UserDefaults.standard.dictionary(forKey: Keys.cuts) as? [String: Double] ?? [:]
        saved[String(currentSession)] = now.timeIntervalSince1970
        UserDefaults.standard.set(saved, forKey: Keys.cuts)
        send(.stop)
    }

    @discardableResult
    private func send(_ command: BraceletProtocol.Command, session id: UInt32 = 0, sequence: UInt32 = 0) -> Bool {
        guard let peripheral, peripheral.state == .connected, let controlCharacteristic, link == .ready else { return false }
        peripheral.writeValue(BraceletProtocol.command(command, session: id, sequence: sequence),
                              for: controlCharacteristic, type: .withResponse)
        return true
    }

    private func sendStart() {
        if send(.start, session: currentSession) { lastCommandUptime = ProcessInfo.processInfo.systemUptime }
    }

    /// Aligne le bracelet sur ce que l'utilisateur a demandé, d'après chaque message reçu.
    private func reconcile(_ packet: AudioPacket) {
        let uptime = ProcessInfo.processInfo.systemUptime
        let heartbeat = packet.frames.isEmpty
        if verifyAfterLaunch {
            // Sans message d'état ni trame de la session courante, on attend.
            if packet.recording, packet.session == currentSession {
                verifyAfterLaunch = false
                sessionConfirmed = true
            } else if heartbeat {
                verifyAfterLaunch = false
                setIntent(.stopped)
                message = "L'app a été relancée et le bracelet n'enregistre plus. Appuyez sur Démarrer."
            } else {
                return
            }
        }
        if packet.recording, packet.session == currentSession { sessionConfirmed = true }
        if packet.charging, intent == .recording {
            // En charge, le bracelet coupe son micro : on le dit, sans reprise automatique.
            endSession()
            setIntent(.paused)
            message = "Bracelet en charge : l'enregistrement est arrêté."
            return
        }
        guard uptime - lastCommandUptime > 3 else { return }
        if intent == .recording {
            if packet.full, !packet.recording {
                if sessionConfirmed {
                    session?.cuts[currentSession] = Date()
                    setIntent(.paused)
                    message = "Mémoire du bracelet pleine : son micro s'est arrêté. Ce qui était en mémoire est en cours de récupération."
                    RecordingNotifier.showFailure("Mémoire du bracelet pleine, enregistrement arrêté.")
                } else {
                    sendStart()
                }
            } else if !packet.recording {
                if sessionConfirmed {
                    // Le bracelet a redémarré : nouvelle session.
                    beginNewSession()
                    message = "Le bracelet a redémarré : le son qu'il gardait en mémoire est perdu."
                }
                sendStart()
            } else if !sessionConfirmed || (heartbeat && packet.session != currentSession) {
                // Le bracelet peut encore être sur une ancienne session (pause puis reprise hors de portée).
                // Répéter START pour la session en cours ne change rien.
                sendStart()
            }
        } else if packet.recording {
            if send(.stop) { lastCommandUptime = uptime }
        }
    }

    /// Accusé de réception, au plus une fois par seconde, et seulement après écriture sur disque.
    private func acknowledgeIfDue() {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard uptime - lastAckUptime >= 1, link == .ready else { return }
        perform {
            guard let ack = try session?.flushForAcknowledgement(), ack != sentAck else { return }
            if send(.acknowledge, session: ack.session, sequence: ack.sequence) {
                sentAck = ack
                lastAckUptime = uptime
            }
        }
    }

    // MARK: - Fichiers

    func delete(_ url: URL) {
        guard url.lastPathComponent != activeSegment?.lastPathComponent else { return }
        do {
            try store?.delete(url)
            AudioExports.removeAll()
        } catch {
            message = "Suppression impossible : \(error.localizedDescription)"
        }
        recordingsRevision += 1
    }

    func deleteAll() {
        guard let urls = try? store?.segmentURLs() else { return }
        urls.forEach(delete)
    }

    /// La rétention ne s'applique que lorsque l'app s'exécute : lancement, retour au premier plan, fin de segment.
    func purge() {
        do {
            let removed = try store?.purge(retentionDays: retentionDays, keeping: activeSegment) ?? 0
            if removed > 0 { recordingsRevision += 1 }
        } catch {
            message = "Purge impossible : \(error.localizedDescription)"
        }
    }

    // MARK: - Cycle de vie

    func appBecameActive() {
        RecordingNotifier.clear()
        purge()
        musicFilter.sample(force: true)
        uploader.sweep()
        Task { notificationsDenied = await RecordingNotifier.isDenied() }
    }

    func appEnteredBackground() {
        if intent == .recording {
            RecordingNotifier.show("L'audio du bracelet est enregistré et envoyé à votre serveur. Ouvrez l'app pour l'arrêter.")
        }
    }

    // MARK: - Interne

    private func makeSession() -> CaptureSession? {
        guard let store else { return nil }
        return CaptureSession(
            directory: store.directory,
            segmentDuration: Double(segmentMinutes) * 60,
            protection: RecordingStore.protection,
            onSegmentOpened: { [weak self] url in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    try? RecordingStore.excludeFromBackup(url)
                    self.activeSegment = url
                    self.recordingsRevision += 1
                    if UIApplication.shared.applicationState == .background {
                        RecordingNotifier.show("Un nouveau segment audio vient de commencer.")
                    }
                }
            },
            onSegmentClosed: { [weak self] url in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.activeSegment = nil
                    self.recordingsRevision += 1
                    self.purge()
                    self.musicFilter.sample(force: true)
                    self.uploader.sweep()
                }
            })
    }

    private func setIntent(_ value: RecordingIntent) {
        intent = value
        UserDefaults.standard.set(value.rawValue, forKey: Keys.intent)
    }

    /// Abonnement dès la connexion : le bracelet peut ainsi rendre ce qu'il a gardé en mémoire.
    private func subscribe() {
        guard let peripheral, peripheral.state == .connected, let audioCharacteristic, controlCharacteristic != nil else { return }
        peripheral.setNotifyValue(true, for: audioCharacteristic)
    }

    private func perform(_ work: () throws -> Void) {
        do { try work() } catch { fail("Erreur d'écriture : \(error.localizedDescription)") }
    }

    private func fail(_ text: String) {
        if intent == .recording {
            send(.stop)
            setIntent(.stopped)
        }
        message = text
        RecordingNotifier.clear()
        RecordingNotifier.showFailure(text)
    }

    /// Toutes les 30 s d'horloge. Aussi appelé à la réception d'un message : en arrière-plan, la minuterie
    /// ne tourne que quand le Bluetooth réveille l'app, désormais toutes les 5 s en silence.
    private func periodicWork() {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard uptime - lastPeriodic >= 30 else { return }
        lastPeriodic = uptime
        uploader.sweep()
        reportListeningIfNeeded()
        refreshRadioSettings()
    }

    func refreshRadioSettings() {
        guard link == .ready, let peripheral, let linkCharacteristic else { return }
        peripheral.readValue(for: linkCharacteristic)
    }

    private func refresh() {
        // Fermeture d'un segment sans données depuis 10 s, pour l'envoyer.
        perform { try session?.closeIfIdle(now: Date()) }
        acknowledgeIfDue()
        if let session, stats != session.stats { stats = session.stats }
        let uptime = ProcessInfo.processInfo.systemUptime
        // En silence, le bracelet n'envoie qu'un état toutes les 5 s.
        let receiving = uptime - lastAudioUptime < 7 && boardRecording
        if receivingAudio != receiving { receivingAudio = receiving }
        if uptime - speedWindow.start >= 5 {
            speed = Double(speedWindow.frames) * BraceletProtocol.frameDurationSeconds / (uptime - speedWindow.start)
            if boardBacklog > 250 { bestCatchUp = max(bestCatchUp, speed) }
            speedWindow = (uptime, 0)
        }
        // Nouvel essai d'envoi toutes les 30 s tant que l'app s'exécute.
        periodicWork()
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        link = .connecting
        // Une demande de connexion n'expire pas : elle aboutira quand le bracelet réapparaîtra, même en arrière-plan.
        central.connect(p)
    }

    private func reconnectKnownDevice() {
        guard central.state == .poweredOn, let knownDevice,
              let p = central.retrievePeripherals(withIdentifiers: [knownDevice]).first else { return }
        if p.state == .connected {
            peripheral = p
            p.delegate = self
            discover(p)
        } else {
            connect(p)
        }
    }

    /// La première minute après le débranchement est ignorée : la valeur peut dater d'avant la charge.
    private func logBattery() {
        guard powerKnown, !usbPowered, let percent = batteryReading, Date().timeIntervalSince(unpluggedAt) > 60 else { return }
        updateBatteryLog { $0.record(percent: percent, at: Date()) }
    }

    private func updateBatteryLog(_ change: (inout BatteryLog) -> Void) {
        var log = batteryLog
        change(&log)
        guard log != batteryLog else { return }
        batteryLog = log
        BatteryHistoryFile.save(log)
    }

    private func discover(_ p: CBPeripheral) {
        link = .discovering
        p.discoverServices([Self.audioService, Self.batteryService])
    }

    private func resetPeripheral() {
        audioCharacteristic = nil
        controlCharacteristic = nil
        linkCharacteristic = nil
        radioSettings = nil
        batteryReading = nil
        batteryPercent = nil
        usbPowered = false
        powerKnown = false
        charging = false
        sentAck = nil
    }

    private func linkLost() {
        // Peut être appelé deux fois (Bluetooth coupé puis déconnexion) : ne compter qu'une coupure.
        let wasReady = link == .ready
        resetPeripheral()
        if wasReady {
            session?.connectionLost()
            if intent == .recording { disconnections += 1 }
            link = .connecting
        }
    }

    /// Au premier état connu après le lancement : reprendre uniquement une session restaurée par le système.
    private func resolveLaunch() {
        guard !launchResolved else { return }
        launchResolved = true
        if !restored {
            // Le bracelet a pu continuer seul : on vérifiera auprès de lui avant de reprendre.
            intent = intentBeforeLaunch
            verifyAfterLaunch = intent == .recording
        }
    }
}

extension BraceletManager: @preconcurrency CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard let p = peripherals.first(where: { $0.identifier == knownDevice }) else { return }
        restored = true
        peripheral = p
        p.delegate = self
        intent = intentBeforeLaunch
        // Si l'audio était déjà abonné, des valeurs peuvent arriver avant la redécouverte des services.
        if intent == .recording {
            RecordingNotifier.show("Enregistrement repris après relance de l'app par iOS.")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            resolveLaunch()
            link = .idle
            reconnectKnownDevice()
        case .poweredOff, .resetting:
            linkLost()
            link = .bluetoothUnavailable("Bluetooth désactivé ou en cours de réinitialisation.")
        case .unauthorized:
            resolveLaunch()
            linkLost()
            link = .bluetoothUnavailable("Autorisez le Bluetooth dans Réglages > Mnemo.")
        case .unsupported:
            resolveLaunch()
            link = .bluetoothUnavailable("Bluetooth LE indisponible (cas du simulateur).")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? "Sans nom"
        let item = DiscoveredBracelet(peripheral: p, name: name, rssi: RSSI.intValue)
        if let i = discovered.firstIndex(where: { $0.id == item.id }) {
            discovered[i] = item
        } else {
            discovered.append(item)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p.identifier == knownDevice else { central.cancelPeripheralConnection(p); return }
        discover(p)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p.identifier == knownDevice else { return }
        connect(p)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p.identifier == knownDevice else { return }
        linkLost()
        if central.state == .poweredOn { connect(p) }
    }
}

extension BraceletManager: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = p.services?.first(where: { $0.uuid == Self.audioService }) else {
            link = .incompatible("Service du bracelet introuvable.")
            return
        }
        p.discoverCharacteristics([Self.audioData, Self.control, Self.linkSettings], for: service)
        if let battery = p.services?.first(where: { $0.uuid == Self.batteryService }) {
            p.discoverCharacteristics([Self.batteryLevel], for: battery)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if service.uuid == Self.batteryService {
            for c in service.characteristics ?? [] where c.uuid == Self.batteryLevel {
                p.setNotifyValue(true, for: c)
                p.readValue(for: c)
            }
            return
        }
        audioCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.audioData })
        linkCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.linkSettings })
        controlCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.control })
        guard audioCharacteristic != nil, controlCharacteristic != nil else {
            link = .incompatible("Version du bracelet incompatible.")
            return
        }
        subscribe()
    }

    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        resetPeripheral()
        discover(p)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.audioData else { return }
        if let error {
            fail("Le bracelet refuse la liaison (\(error.localizedDescription)). Si cet iPhone n'est pas encore appairé, ouvrez la fenêtre d'appairage depuis le Mac.")
        } else if c.isNotifying {
            link = .ready
            sendSensitivity()
            mtu = p.maximumWriteValueLength(for: .withoutResponse) + 3
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        // Chaque réveil par le bracelet est l'occasion de relever la sortie audio (au plus toutes les 5 s).
        musicFilter.sample()
        if c.uuid == Self.linkSettings {
            let b = [UInt8](c.value ?? Data())
            if error == nil, b.count == 6 {
                let v = (0..<3).map { Int(b[2 * $0]) | Int(b[2 * $0 + 1]) << 8 }
                let interval = Double(v[0]) * 1.25
                radioSettings = String(format: "%.0f ms, may skip %d (answers every %.2f s when idle), drop after %.0f s",
                                       interval, v[1], interval * Double(v[1] + 1) / 1000, Double(v[2]) / 100)
            }
            return
        }
        if c.uuid == Self.batteryLevel {
            // 255 : le bracelet n'a pas de mesure valable.
            batteryReading = c.value?.first.map(Int.init).flatMap { $0 <= 100 ? $0 : nil }
            batteryPercent = usbPowered ? nil : batteryReading
            logBattery()
            return
        }
        guard c.uuid == Self.audioData, error == nil, let value = c.value,
              let packet = AudioPacket(value) else { return }
        if packet.usbPowered {
            if !powerKnown || !usbPowered { updateBatteryLog { $0.close() } }
        } else if usbPowered {
            unpluggedAt = Date()
        }
        powerKnown = true
        usbPowered = packet.usbPowered
        boardGating = packet.gating
        noteListening(packet)
        if let sound = packet.sound, viewingLevel {
            soundHistory.append(SoundSample(time: Date(), sound: sound, open: packet.gateOpen))
            if soundHistory.count > 200 { soundHistory.removeFirst(soundHistory.count - 200) }
        } else if (packet.sound != nil) != viewingLevel, now2() - lastLevelCommand > 2 {
            sendLevelViewing()
        }
        gateOpen = packet.gateOpen
        // Le réglage de l'app fait foi (le bracelet revient au tri actif après un redémarrage).
        let now = ProcessInfo.processInfo.systemUptime
        if packet.gating != skipSilence, now - lastGateUptime > 2, send(.setGate, session: skipSilence ? 1 : 0) {
            lastGateUptime = now
        }
        // En silence, le bracelet écoute même s'il n'envoie rien.
        if packet.recording, packet.gating, !packet.gateOpen { lastAudioUptime = now }
        charging = packet.charging
        batteryPercent = usbPowered ? nil : batteryReading
        if link != .ready, c.isNotifying {
            link = .ready
            sendSensitivity()
            mtu = p.maximumWriteValueLength(for: .withoutResponse) + 3
        }
        boardRecording = packet.recording
        boardFull = packet.full
        boardBacklog = Int(packet.backlog)
        if !packet.frames.isEmpty {
            lastAudioUptime = ProcessInfo.processInfo.systemUptime
            speedWindow.frames += packet.frames.count
        }
        perform { try session?.ingest(packet, now: Date()) }
        reconcile(packet)
        acknowledgeIfDue()
        perform { try session?.closeIfIdle(now: Date()) }
        periodicWork()
    }
}

private enum BatteryHistoryFile {
    static let url = URL.applicationSupportDirectory.appendingPathComponent("battery-cycles.json")

    static func load() -> BatteryLog {
        (try? JSONDecoder().decode(BatteryLog.self, from: Data(contentsOf: url))) ?? BatteryLog()
    }

    static func save(_ log: BatteryLog) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Lisible en arrière-plan, écran verrouillé.
        try? JSONEncoder().encode(log).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
