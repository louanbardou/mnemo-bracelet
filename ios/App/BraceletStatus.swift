import SwiftUI

/// A value copy of everything the Settings screen and the status dot show, so that the wording is decided
/// in one place (and the DEBUG sample data can stand in for the managers).
struct BraceletStatus {
    var link: LinkState
    var intent: RecordingIntent
    var paired: Bool
    var receivingAudio: Bool
    var batteryPercent: Int?
    var usbPowered: Bool
    var charging: Bool
    var canRecord: Bool
    var lastSync: Date?
    var pending: Int
    var batteryCaption: String? = nil
    var isSample = false

    var ready: Bool { link == .ready }

    private var bluetoothOff: Bool {
        if case .bluetoothUnavailable = link { return true }
        return false
    }

    var connectionTitle: String {
        switch link {
        case .bluetoothUnavailable: return "Bluetooth unavailable"
        case .idle: return paired ? "Bracelet not connected" : "No bracelet paired"
        case .scanning: return "Searching for a bracelet…"
        case .connecting: return "Waiting for the bracelet…"
        case .discovering: return "Connecting…"
        case .ready: return "Bracelet connected"
        case .incompatible: return "Bracelet incompatible"
        }
    }

    /// Why the connection card needs an explanation, if it does.
    var connectionProblem: String? {
        switch link {
        case .bluetoothUnavailable(let why), .incompatible(let why): return EnglishText.translate(why)
        case .connecting where paired: return "It reconnects automatically when it is in range."
        default: return nil
        }
    }

    // MARK: Battery (an estimate; never invent a value)

    var batteryValue: String { batteryPercent.map { "\($0)%" } ?? "—" }

    var batteryDescription: String {
        if let batteryCaption { return batteryCaption }
        if batteryPercent != nil {
            return charging ? "Battery · charging" : "Battery · estimated from voltage"
        }
        if !ready { return "Battery · unavailable while not connected" }
        if charging { return "Charging · level unavailable" }
        if usbPowered { return "USB power · level unavailable" }
        return "Battery · unavailable"
    }

    var batteryColor: Color {
        guard let percent = batteryPercent else { return Theme.track }
        if percent <= 15 { return Theme.redBright }
        return percent <= 30 ? Theme.orange : Theme.green
    }

    // MARK: Status row

    var statusText: String {
        switch intent {
        case .recording:
            if !ready { return "Out of range · bracelet keeps recording" }
            return receivingAudio ? "Listening" : "Armed · no audio received"
        case .paused:
            if charging { return "Charging · paused" }
            return ready ? "Paused" : "Paused · out of range"
        case .stopped:
            if bluetoothOff { return "Bluetooth unavailable" }
            if !paired { return "No bracelet" }
            if !ready { return link == .connecting ? "Out of range" : "Not connected" }
            return charging ? "Charging" : "Off"
        }
    }

    // MARK: Status dot

    enum Indicator {
        case connected, listening, noAudio, outOfRange, paused, disconnected

        var label: String? {
            switch self {
            case .connected: return nil
            case .listening: return "REC"
            case .noAudio: return "NO AUDIO"
            case .outOfRange: return "REC · OUT OF RANGE"
            case .paused: return "PAUSED"
            case .disconnected: return "OFFLINE"
            }
        }

        var color: Color {
            switch self {
            case .connected, .listening: return Theme.green
            case .noAudio, .outOfRange, .paused: return Theme.orange
            case .disconnected: return Theme.textMuted
            }
        }

        var spoken: String {
            switch self {
            case .connected: return "Bracelet connected, not recording"
            case .listening: return "Recording"
            case .noAudio: return "Recording armed, no audio received"
            case .outOfRange: return "Recording, bracelet out of range and keeping the audio"
            case .paused: return "Recording paused"
            case .disconnected: return "Bracelet not connected, not recording"
            }
        }
    }

    var indicator: Indicator {
        switch intent {
        case .recording:
            if !ready { return .outOfRange }
            return receivingAudio ? .listening : .noAudio
        case .paused: return .paused
        case .stopped: return ready ? .connected : .disconnected
        }
    }
}

extension BraceletStatus {
    @MainActor
    init(_ bracelet: BraceletManager, _ uploader: Uploader) {
        self.init(link: bracelet.link, intent: bracelet.intent, paired: bracelet.knownDevice != nil,
                  receivingAudio: bracelet.receivingAudio, batteryPercent: bracelet.batteryPercent,
                  usbPowered: bracelet.usbPowered, charging: bracelet.charging,
                  canRecord: bracelet.store != nil, lastSync: uploader.lastSuccess, pending: uploader.pending)
    }

    /// The live state, or the mockup's values when a DEBUG build is launched with `-sampleData`.
    @MainActor
    static func current(_ bracelet: BraceletManager, _ uploader: Uploader) -> BraceletStatus {
        #if DEBUG
        if let sample = DebugOptions.sampleStatus { return sample }
        #endif
        return BraceletStatus(bracelet, uploader)
    }
}

/// The manager and the uploader still publish French messages. This maps the known ones to English
/// and shows any other text unchanged, so nothing is ever hidden.
enum EnglishText {
    private static let exact: [String: String] = [
        "Impossible de créer le dossier d'enregistrement.": "The recordings folder could not be created.",
        "L'app a été relancée et le bracelet n'enregistre plus. Appuyez sur Démarrer.":
            "The app was relaunched and the bracelet is no longer recording. Tap Start recording.",
        "Bracelet en charge : l'enregistrement est arrêté.": "The bracelet is charging: recording has stopped.",
        "Mémoire du bracelet pleine : son micro s'est arrêté. Ce qui était en mémoire est en cours de récupération.":
            "The bracelet's memory is full, so its microphone stopped. The stored audio is being retrieved.",
        "Le bracelet a redémarré : le son qu'il gardait en mémoire est perdu.":
            "The bracelet restarted: the audio it was holding in memory is lost.",
        "Bluetooth désactivé ou en cours de réinitialisation.": "Bluetooth is off or resetting.",
        "Autorisez le Bluetooth dans Réglages > Mnemo.": "Allow Bluetooth in iOS Settings > Mnemo.",
        "Bluetooth LE indisponible (cas du simulateur).": "Bluetooth LE is not available (as in the Simulator).",
        "Service du bracelet introuvable.": "The bracelet service was not found.",
        "Version du bracelet incompatible.": "This bracelet version is incompatible.",
        "Clé d'envoi absente de cette version de l'app.": "The upload key is missing from this build of the app.",
        "Le serveur refuse la clé.": "The server rejects the upload key.",
        "Disque du serveur plein : les fichiers restent sur l'iPhone.": "The server disk is full: files stay on the iPhone.",
        "Serveur injoignable.": "The server cannot be reached.",
    ]

    private static let prefixes: [(String, String)] = [
        ("Suppression impossible : ", "Could not delete: "),
        ("Purge impossible : ", "Could not clean up old files: "),
        ("Erreur d'écriture : ", "Write error: "),
    ]

    static func translate(_ text: String) -> String {
        if let english = exact[text] { return english }
        for (french, english) in prefixes where text.hasPrefix(french) {
            return english + text.dropFirst(french.count)
        }
        let pairing = "Le bracelet refuse la liaison ("
        if text.hasPrefix(pairing), let end = text.range(of: "). Si cet iPhone") {
            let reason = text[text.index(text.startIndex, offsetBy: pairing.count)..<end.lowerBound]
            return "The bracelet refused the connection (\(reason)). If this iPhone is not paired yet, open the pairing window from the Mac."
        }
        if text.hasPrefix("Envoi refusé (code "), let code = Int(text.filter(\.isNumber)) {
            return "Upload refused (code \(code))."
        }
        return text
    }
}

/// The status dot shown at the top right of every screen. Colour, shape and a short label all differ between
/// states. While a session exists it opens pause/resume/stop; otherwise it leads to Settings.
struct RecordingIndicator: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @Environment(\.openSettingsTab) private var openSettings
    var compact = false

    var body: some View {
        let status = BraceletStatus.current(bracelet, uploader)
        if status.intent == .stopped {
            Button(action: openSettings) { mark(status.indicator) }
                .accessibilityLabel(status.indicator.spoken)
                .accessibilityHint("Opens Settings")
        } else {
            Menu {
                if !status.isSample {
                    if status.intent == .recording {
                        Button("Pause recording", systemImage: "pause.fill") { bracelet.pauseRecording() }
                    } else {
                        Button("Resume recording", systemImage: "record.circle") { bracelet.resumeRecording() }
                            .disabled(status.charging)
                    }
                    Button("Stop recording", systemImage: "stop.fill", role: .destructive) { bracelet.stopRecording() }
                }
                Button("Open Settings", systemImage: "gearshape", action: openSettings)
            } label: {
                mark(status.indicator)
            }
            .accessibilityLabel(status.indicator.spoken)
            .accessibilityHint("Shows recording controls")
        }
    }

    private func mark(_ indicator: BraceletStatus.Indicator) -> some View {
        HStack(spacing: 6) {
            // In a navigation bar there is only room for the label while a session exists.
            if let label = indicator.label, !(compact && indicator == .disconnected) {
                Text(compact && indicator == .outOfRange ? "REC" : label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(indicator.color)
                    .lineLimit(1)
                    .fixedSize()
            }
            shape(indicator).frame(width: 12, height: 12)
        }
        .padding(.horizontal, compact && indicator.label != nil ? 6 : 0)
        .frame(minWidth: 32, minHeight: 32, alignment: compact ? .center : .trailing)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func shape(_ indicator: BraceletStatus.Indicator) -> some View {
        switch indicator {
        case .connected, .listening, .noAudio:
            Circle().fill(indicator.color)
        case .outOfRange:
            ZStack {
                Circle().strokeBorder(indicator.color, lineWidth: 2)
                Circle().fill(indicator.color).frame(width: 4, height: 4)
            }
        case .paused:
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 1).frame(width: 4)
                RoundedRectangle(cornerRadius: 1).frame(width: 4)
            }
            .foregroundStyle(indicator.color)
        case .disconnected:
            Circle().strokeBorder(indicator.color, lineWidth: 2)
        }
    }
}

private struct OpenSettingsTabKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openSettingsTab: () -> Void {
        get { self[OpenSettingsTabKey.self] }
        set { self[OpenSettingsTabKey.self] = newValue }
    }
}
