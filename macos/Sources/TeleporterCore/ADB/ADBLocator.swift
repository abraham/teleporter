import Foundation

/// Resolves the `adb` binary installed via Homebrew (`android-platform-tools`) or Android SDK.
public struct ADBLocator: Sendable {
    public static let defaultSearchPaths: [String] = [
        "/opt/homebrew/bin/adb",
        "/usr/local/bin/adb",
        "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb",
    ]

    public static func locate(
        overridePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        if let overridePath, !overridePath.isEmpty, isExecutable(overridePath) {
            return overridePath
        }
        for candidate in defaultSearchPaths where isExecutable(candidate) {
            return candidate
        }
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/adb"
                if isExecutable(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}
