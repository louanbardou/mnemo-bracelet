import Foundation

/// Protocole du firmware `firmware/bracelet` (le nôtre). Tout est en little-endian.
public enum BraceletProtocol {
    public static let advertisedName = "Bracelet-test"
    public static let serviceUUID = "73AF9C72-93FD-4C1D-9084-67E9297D4CE6"
    public static let audioUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A01"
    /// Service Bluetooth standard « Battery ».
    public static let batteryServiceUUID = "180F"
    public static let batteryLevelUUID = "2A19"
    /// Réglages radio réellement en place : intervalle (x 1,25 ms), rendez-vous sautables, délai de coupure (x 10 ms).
    public static let linkUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A03"
    public static let controlUUID = "2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B2A02"
    /// session u32, seq u32, index u32, drapeaux u8, nombre u8, encode_us u16, abandons u16,
    /// désalignés u16, retard u32 ; puis nombre × [longueur u8, paquet Opus].
    public static let headerSize = 24
    public static let maxFrameBytes = 150
    public static let codecID: UInt8 = 21
    /// 320 échantillons à 32 MHz / 31 / 64 = 16129 Hz (déclarés 16 kHz à Opus).
    public static let frameDurationSeconds = 320.0 / (32_000_000.0 / 31.0 / 64.0)
    public static let samplesPerFrame16k = 320
    public static let samplesPerFrame48k = 960

    /// setGate : le champ session vaut 0 (tout envoyer) ou 1 (sauter les silences).
    public enum Command: UInt8 { case start = 1, stop = 2, acknowledge = 3, setGate = 4, viewLevel = 5, sensitivity = 6, minimumDuration = 7, fixedThreshold = 8 }

    public static func command(_ command: Command, session: UInt32 = 0, sequence: UInt32 = 0) -> Data {
        var d = Data([command.rawValue])
        d.appendLE(session)
        d.appendLE(sequence)
        return d
    }

    /// Une session porte l'heure de son démarrage (secondes Unix) : chaque trame est ainsi datée,
    /// même reçue longtemps après.
    public static func date(session: UInt32, index: UInt32) -> Date {
        Date(timeIntervalSince1970: Double(session) + Double(index) * frameDurationSeconds)
    }
}

public struct SoundLevel: Equatable {
    /// Décalage vers des « dB » approximatifs de niveau sonore : fiche ICS-43434 (-26 dBFS à 94 dB SPL)
    /// et gain de +18 dB à la capture. Non étalonné.
    public static let approximateOffset = 102.0
    public var level: Double
    public var floor: Double
    public var threshold: Double
}

public struct AudioPacket: Equatable {
    public var session: UInt32
    /// Numéro de la première trame (continu depuis le démarrage de la carte).
    public var sequence: UInt32
    /// Position de la première trame dans la session.
    public var index: UInt32
    public var recording: Bool
    public var full: Bool
    public var flashError: Bool
    /// Alimenté par USB : le niveau de batterie n'est alors pas mesurable.
    public var usbPowered: Bool
    /// Branché sur un chargeur (USB sans ordinateur) : le bracelet n'enregistre pas.
    public var charging: Bool
    /// Le seuil sonore laisse passer le son en ce moment.
    public var gateOpen: Bool
    /// Le bracelet saute les silences.
    public var gating: Bool
    /// Présent seulement quand l'écran « Sound level » est ouvert (décibels pleine échelle).
    public var sound: SoundLevel?
    public var encodeMicroseconds: UInt16
    public var boardDropped: UInt16
    public var misaligned: UInt16
    /// Trames encore sur le bracelet, non confirmées.
    public var backlog: UInt32
    /// Vide : simple message d'état.
    public var frames: [Data]

    public init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= BraceletProtocol.headerSize else { return nil }
        func le(_ i: Int, _ n: Int) -> UInt32 { (0..<n).reduce(0) { $0 | UInt32(b[i + $1]) << UInt32(8 * $1) } }
        session = le(0, 4)
        sequence = le(4, 4)
        index = le(8, 4)
        recording = b[12] & 1 != 0
        full = b[12] & 2 != 0
        flashError = b[12] & 4 != 0
        usbPowered = b[12] & 8 != 0
        charging = b[12] & 16 != 0
        gateOpen = b[12] & 32 != 0
        gating = b[12] & 64 != 0
        encodeMicroseconds = UInt16(le(14, 2))
        boardDropped = UInt16(le(16, 2))
        misaligned = UInt16(le(18, 2))
        backlog = le(20, 4)
        var list: [Data] = []
        var i = BraceletProtocol.headerSize
        if b[12] & 128 != 0 {
            guard b.count >= i + 3 else { return nil }
            sound = SoundLevel(level: -Double(b[i]), floor: -Double(b[i + 1]), threshold: -Double(b[i + 2]))
            i += 3
        }
        for _ in 0..<Int(b[13]) {
            guard i < b.count else { return nil }
            let n = Int(b[i])
            guard n > 0, n <= BraceletProtocol.maxFrameBytes, i + 1 + n <= b.count else { return nil }
            list.append(Data(b[(i + 1)..<(i + 1 + n)]))
            i += 1 + n
        }
        guard i == b.count else { return nil }
        frames = list
    }
}
