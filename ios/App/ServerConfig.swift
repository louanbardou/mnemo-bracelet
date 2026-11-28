import Foundation

/// Your server, from `Secrets.xcconfig` (MNEMO_HOST, host name only). See docs/BUILD.md.
enum ServerConfig {
    static let host: String = {
        let value = (Bundle.main.object(forInfoDictionaryKey: "MnemoHost") as? String) ?? ""
        return value.isEmpty ? "example.invalid" : value
    }()

    static func url(_ path: String) -> URL {
        URL(string: "https://\(host)/bracelet/api/\(path)") ?? URL(string: "https://example.invalid/")!
    }
}
