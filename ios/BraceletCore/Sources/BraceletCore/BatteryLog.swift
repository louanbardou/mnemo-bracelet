import Foundation

/// Une décharge : du débranchement jusqu'à la recharge suivante.
public struct BatteryCycle: Codable, Equatable, Identifiable {
    public var start: Date
    /// Dernière mesure reçue sur batterie.
    public var end: Date
    public var startPercent: Int
    public var endPercent: Int
    public var id: Date { start }
    public var duration: TimeInterval { end.timeIntervalSince(start) }
    public var used: Int { max(startPercent - endPercent, 0) }
}

/// Historique des cycles. Le pourcentage est une estimation d'après la tension.
public struct BatteryLog: Codable, Equatable {
    /// La plus ancienne d'abord.
    public private(set) var cycles: [BatteryCycle] = []
    /// Le dernier cycle est encore en cours.
    public private(set) var isOpen = false

    /// Remontée du niveau qui trahit une recharge faite hors de portée de l'iPhone.
    static let rechargeJump = 10
    /// Sans mesure pendant ce temps, on ne sait pas ce qui s'est passé (éteint, rechargé) : nouveau cycle.
    static let maximumGap: TimeInterval = 12 * 3600
    /// Un cycle compte dans la moyenne à partir de cette baisse et de cette durée.
    static let minimumUsed = 20
    static let minimumDuration: TimeInterval = 3600

    public init() {}

    public var current: BatteryCycle? { isOpen ? cycles.last : nil }
    public var past: [BatteryCycle] { isOpen ? Array(cycles.dropLast()) : cycles }

    /// Une mesure reçue alors que le bracelet est sur batterie.
    public mutating func record(percent: Int, at date: Date) {
        if let last = current, percent < last.endPercent + Self.rechargeJump,
           date.timeIntervalSince(last.end) <= Self.maximumGap {
            guard date >= last.end else { return }
            cycles[cycles.count - 1].end = date
            cycles[cycles.count - 1].endPercent = percent
        } else {
            close()
            cycles.append(BatteryCycle(start: date, end: date, startPercent: percent, endPercent: percent))
            isOpen = true
        }
    }

    /// Le bracelet est branché, ou l'historique est coupé : le cycle est terminé.
    public mutating func close() {
        guard isOpen else { return }
        isOpen = false
        // Un simple débranchement de quelques minutes n'est pas un cycle.
        if let last = cycles.last, last.duration < 600, last.used < 5 { cycles.removeLast() }
        if cycles.count > 500 { cycles.removeFirst(cycles.count - 500) }
    }

    private var measured: [BatteryCycle] {
        cycles.filter { $0.used >= Self.minimumUsed && $0.duration >= Self.minimumDuration }
    }
    /// Nombre de cycles assez longs pour compter (celui en cours compris).
    public var measuredCount: Int { measured.count }

    /// Durée moyenne estimée de 100 % à 0 % ; les longs cycles pèsent davantage. nil sans mesure suffisante.
    public var fullChargeDuration: TimeInterval? {
        let used = measured.reduce(0) { $0 + $1.used }
        return used > 0 ? measured.reduce(0) { $0 + $1.duration } * 100 / Double(used) : nil
    }

    public var remaining: TimeInterval? {
        guard let full = fullChargeDuration, let current else { return nil }
        return full * Double(current.endPercent) / 100
    }
}
