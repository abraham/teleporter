import Foundation

/// Single source of truth for resolving Teleporter Studio's version and HTTP User-Agent
/// from the running `.app` bundle's `Info.plist`, with a safe fallback for CLI/test runs.
public enum TeleporterVersion {
    public static let fallbackVersion = "0.1.1"

    public static func current(bundle: Bundle = .main) -> String {
        current(infoDictionary: bundle.infoDictionary)
    }

    public static func current(infoDictionary: [String: Any]?) -> String {
        guard let raw = infoDictionary?["CFBundleShortVersionString"] as? String else {
            return fallbackVersion
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "__VERSION__" else {
            return fallbackVersion
        }
        return trimmed
    }

    public static func userAgent(bundle: Bundle = .main) -> String {
        userAgent(infoDictionary: bundle.infoDictionary)
    }

    public static func userAgent(infoDictionary: [String: Any]?) -> String {
        "TeleporterStudio/\(current(infoDictionary: infoDictionary))"
    }
}
