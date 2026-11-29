import Foundation

/// État des synchronisations, tel que le donne `GET /bracelet/api/health`.
public struct HealthReport: Codable, Equatable, Sendable {
    public struct Problem: Codable, Equatable, Sendable, Identifiable {
        public let code: String
        public let message: String
        public let since: Date?
        public var id: String { code }

        public init(code: String, message: String, since: Date? = nil) {
            self.code = code
            self.message = message
            self.since = since
        }
    }

    public var checkedAt: Date?
    public var problems: [Problem]
    public var lastExport: Date?
    public var lastSegment: Date?
    public var lastTranscription: Date?
    public var lastOverview: Date?
    /// Par source de l'export : dernière donnée reçue par le Mac. Pour information seulement.
    public var sources: [String: Date]

    public init(checkedAt: Date?, problems: [Problem], lastExport: Date? = nil, lastSegment: Date? = nil,
                lastTranscription: Date? = nil, lastOverview: Date? = nil, sources: [String: Date] = [:]) {
        self.checkedAt = checkedAt
        self.problems = problems
        self.lastExport = lastExport
        self.lastSegment = lastSegment
        self.lastTranscription = lastTranscription
        self.lastOverview = lastOverview
        self.sources = sources
    }

    private struct Wire: Decodable {
        struct Item: Decodable { let code: String; let message: String; let since: String? }
        struct Info: Decodable {
            struct Export: Decodable { let last_success_at: String?; let sources: [String: String]? }
            struct Voice: Decodable { let last_segment_at: String?; let last_transcribed_at: String? }
            struct Overview: Decodable { let last_trigger_at: String? }
            let export: Export?
            let voice: Voice?
            let overview: Overview?
        }
        let state: String
        let checked_at: String?
        let problems: [Item]
        // Les détails sont facultatifs : une forme inattendue ne cache jamais un problème.
        let info: Lenient<Info>?
    }

    /// Réponse du serveur. Lève une erreur si ce n'est pas un état de santé.
    public static func decode(_ data: Data) throws -> HealthReport {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let format = ISO8601DateFormatter()
        let date: (String?) -> Date? = { $0.flatMap { format.date(from: $0) } }
        var problems = wire.problems.map { Problem(code: $0.code, message: $0.message, since: date($0.since)) }
        if wire.state != "ok" && problems.isEmpty {
            problems = [Problem(code: "unknown", message: "The server reports a problem")]
        }
        let info = wire.info?.value
        return HealthReport(checkedAt: date(wire.checked_at), problems: problems,
                            lastExport: date(info?.export?.last_success_at),
                            lastSegment: date(info?.voice?.last_segment_at),
                            lastTranscription: date(info?.voice?.last_transcribed_at),
                            lastOverview: date(info?.overview?.last_trigger_at),
                            sources: (info?.export?.sources ?? [:]).compactMapValues { date($0) })
    }
}

public enum HealthFetchError: Error, Equatable, Sendable {
    /// Le serveur a répondu, mais pas avec un état de santé (code HTTP).
    case server(Int)
    /// Le serveur n'a pas pu être joint.
    case network
    /// Le téléphone n'a pas de réseau : cela ne dit rien du serveur.
    case offline
}

/// Ce que l'app sait de la santé, conservé d'un lancement à l'autre.
public struct HealthState: Codable, Equatable, Sendable {
    public static let staleAfter: TimeInterval = 20 * 60
    /// Un seul échec ne dit rien : il en faut plusieurs, étalés dans le temps.
    public static let failuresNeeded = 3
    public static let failingFor: TimeInterval = 10 * 60
    /// Au-delà de ce trou entre deux échecs (app fermée), le compte repart.
    public static let failureGap: TimeInterval = 60 * 60

    public private(set) var report: HealthReport?
    public private(set) var failures = 0
    public private(set) var failingSince: Date?
    private var lastFailureAt: Date?
    private var lastFailure: Int?

    public init() {}

    public mutating func succeeded(_ report: HealthReport) {
        self.report = report
        failures = 0
        failingSince = nil
        lastFailureAt = nil
        lastFailure = nil
    }

    public mutating func failed(_ error: HealthFetchError, at now: Date) {
        if error == .offline { return }
        if let last = lastFailureAt, now.timeIntervalSince(last) > Self.failureGap {
            failures = 0
            failingSince = nil
        }
        failures += 1
        failingSince = failingSince ?? now
        lastFailureAt = now
        if case .server(let code) = error { lastFailure = code } else { lastFailure = nil }
    }

    /// Les problèmes à montrer. Vide : rien à l'écran.
    public func problems(at now: Date) -> [HealthReport.Problem] {
        var list = report?.problems ?? []
        if let since = failingSince, let last = lastFailureAt, failures >= Self.failuresNeeded,
           last.timeIntervalSince(since) >= Self.failingFor {
            let message = lastFailure.map { "The server isn’t reporting its status (code \($0))" }
                ?? "The server is unreachable"
            list.append(.init(code: "server_unreachable", message: message, since: since))
        }
        return list
    }

    /// Un rapport reçu déjà périmé vaut « le contrôle ne tourne plus ».
    public static func checkedStale(_ report: HealthReport, at now: Date) -> HealthReport {
        if report.problems.contains(where: { $0.code == "health_stale" }) { return report }
        if let checked = report.checkedAt, now.timeIntervalSince(checked) <= staleAfter { return report }
        var stale = report
        stale.problems = [.init(code: "health_stale", message: "The health check is no longer running",
                                since: report.checkedAt?.addingTimeInterval(staleAfter))]
        return stale
    }
}

/// Une notification par problème et par jour au plus.
public struct HealthNotificationLog: Codable, Equatable, Sendable {
    private var days: [String: String] = [:]

    public init() {}

    public func unannounced(_ problems: [HealthReport.Problem], day: String) -> [HealthReport.Problem] {
        problems.filter { days[$0.code] != day }
    }

    public mutating func announced(_ problems: [HealthReport.Problem], day: String) {
        days = days.filter { $0.value == day }
        for problem in problems { days[problem.code] = day }
    }
}
