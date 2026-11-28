import Foundation

public struct SessionStats: Equatable {
    public var framesSaved = 0
    /// Trames de silence que le bracelet n'a volontairement pas envoyées.
    public var silentFrames = 0
    /// Trous dans une session : trames définitivement perdues.
    public var missingFrames = 0
    public var malformed = 0
    /// Trames captées après un appui sur Pause ou Terminer (bracelet hors de portée) : jetées.
    public var discardedAfterStop = 0
    public var boardDropped = 0
    public var misaligned = 0
    public var maxEncodeMicroseconds = 0
    public init() {}
}

public struct Acknowledgement: Equatable {
    public var session: UInt32
    public var sequence: UInt32
}

/// Écrit les trames reçues du bracelet, en direct ou en rattrapage, dans des segments datés à l'heure de captation.
/// N'est pas thread-safe : tout appel doit venir du même fil (le fil principal dans l'app).
public final class CaptureSession {
    public var segmentDuration: TimeInterval
    /// Pour une session arrêtée par l'utilisateur : rien de capté après cette heure n'est conservé.
    public var cuts: [UInt32: Date] = [:]
    private let directory: URL
    private let protection: FileProtectionType?
    private let onSegmentClosed: (URL) -> Void
    private let onSegmentOpened: (URL) -> Void
    private var writer: SegmentWriter?
    private var writerSession: UInt32 = 0
    private var lastWrite = Date.distantPast
    private var last: (session: UInt32, sequence: UInt32, index: UInt32)?
    private var durable: Acknowledgement?
    private var nextSegmentFollowsReconnect = false
    public private(set) var stats = SessionStats()
    public var activeSegmentURL: URL? { writer?.url }

    public init(directory: URL, segmentDuration: TimeInterval, protection: FileProtectionType? = nil,
                onSegmentOpened: @escaping (URL) -> Void = { _ in },
                onSegmentClosed: @escaping (URL) -> Void = { _ in }) {
        self.directory = directory
        self.segmentDuration = segmentDuration
        self.protection = protection
        self.onSegmentOpened = onSegmentOpened
        self.onSegmentClosed = onSegmentClosed
    }

    /// - Parameter now: heure de réception (sert seulement à fermer un segment resté sans données).
    public func ingest(_ packet: AudioPacket, now: Date) throws {
        stats.boardDropped = Int(packet.boardDropped)
        stats.misaligned = Int(packet.misaligned)
        stats.maxEncodeMicroseconds = max(stats.maxEncodeMicroseconds, Int(packet.encodeMicroseconds))
        for (k, frame) in packet.frames.enumerated() {
            let sequence = packet.sequence &+ UInt32(k)
            let index = packet.index &+ UInt32(k)
            // Même session : les numéros ne font que monter ; en dessous, c'est un renvoi déjà écrit.
            if let last, last.session == packet.session, sequence <= last.sequence { continue }
            var gap = 0
            // Un saut de numéro de séquence est une perte ; un saut de position sans saut de numéro est du silence.
            if let last, last.session == packet.session {
                gap = Int(sequence - last.sequence - 1)
                if index > last.index { stats.silentFrames += max(Int(index - last.index) - Int(sequence - last.sequence), 0) }
            }
            let date = BraceletProtocol.date(session: packet.session, index: index)
            if let cut = cuts[packet.session], date > cut {
                stats.discardedAfterStop += 1
            } else {
                try write(frame, session: packet.session, date: date, gap: gap, now: now)
            }
            last = (packet.session, sequence, index)
        }
    }

    private func write(_ frame: Data, session: UInt32, date: Date, gap: Int, now: Date) throws {
        if let w = writer, session != writerSession || date.timeIntervalSince(w.startDate) >= segmentDuration {
            try closeSegment()
        }
        if writer == nil {
            let w = try SegmentWriter(directory: directory, startDate: date, codecID: BraceletProtocol.codecID,
                                      protection: protection)
            writer = w
            writerSession = session
            onSegmentOpened(w.url)
            if nextSegmentFollowsReconnect {
                try w.markAfterReconnect()
                nextSegmentFollowsReconnect = false
            }
        }
        guard let writer else { return }
        if gap > 0 {
            try writer.appendCounter(.sequenceGap, gap, at: date)
            stats.missingFrames += gap
        }
        try writer.append(frame: frame, at: date)
        stats.framesSaved += 1
        lastWrite = now
    }

    /// Force l'écriture sur disque puis dit jusqu'où le bracelet peut libérer sa mémoire.
    /// En cas d'erreur d'écriture, aucun nouvel accusé n'est produit.
    public func flushForAcknowledgement() throws -> Acknowledgement? {
        try writer?.synchronize()
        if let last { durable = Acknowledgement(session: last.session, sequence: last.sequence) }
        return durable
    }

    /// Ferme un segment resté sans données, pour qu'il puisse être envoyé au serveur.
    public func closeIfIdle(now: Date, after seconds: TimeInterval = 10) throws {
        if writer != nil, now.timeIntervalSince(lastWrite) >= seconds { try closeSegment() }
    }

    public func connectionLost() { nextSegmentFollowsReconnect = true }

    public func resetStats() { stats = SessionStats() }

    public func close() throws { try closeSegment() }

    private func closeSegment() throws {
        guard let w = writer else { return }
        writer = nil
        defer { onSegmentClosed(w.url) }
        try w.close()
    }
}
