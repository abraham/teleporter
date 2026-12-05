import Foundation

public enum FDroidIndexFormat: String, Codable, Equatable, Sendable {
    case v2
    case v1
}

public enum FDroidError: Error, Equatable, Sendable {
    case invalidRepositoryURL(String)
    case httpError(url: String, statusCode: Int)
    case indexNotAvailable
    case jarVerificationFailed(JARVerificationError)
    case archiveError(ZIPArchiveError)
    case decodingFailed(String)
    case checksumMismatch(file: String, expected: String, actual: String)
    case sizeMismatch(file: String, expected: Int, actual: Int)
    case timestampRollback(previous: Int64, received: Int64)
    case timestampMismatch(entryTimestamp: Int64, indexTimestamp: Int64)
    case mergePatchFailed(JSONMergePatchError)
}

public struct FDroidIndexFile: Codable, Equatable, Sendable {
    public let name: String
    public let sha256: String
    public let size: Int?
    public let numPackages: Int?
}

public struct FDroidEntry: Codable, Equatable, Sendable {
    public let timestamp: Int64
    public let version: Int
    public let maxAge: Int?
    public let index: FDroidIndexFile
    public let diffs: [String: FDroidIndexFile]?
}

public struct FDroidRepositoryIndex: Equatable, Sendable {
    public let format: FDroidIndexFormat
    public let name: String
    public let description: String
    public let address: String
    public let timestamp: Int64
    public let apps: [String: FDroidApp]

    public init(
        format: FDroidIndexFormat,
        name: String,
        description: String,
        address: String,
        timestamp: Int64,
        apps: [String: FDroidApp]
    ) {
        self.format = format
        self.name = name
        self.description = description
        self.address = address
        self.timestamp = timestamp
        self.apps = apps
    }
}

public struct FDroidApp: Equatable, Sendable {
    public let packageName: String
    public let name: String
    public let summary: String
    public let description: String
    public let license: String?
    public let categories: [String]
    public let sourceCode: String?
    public let iconPath: String?
    public let screenshots: [String]
    public let added: Int64?
    public let lastUpdated: Int64?
    /// Sorted descending by `versionCode`.
    public let versions: [FDroidPackageVersion]

    public init(
        packageName: String,
        name: String,
        summary: String,
        description: String,
        license: String? = nil,
        categories: [String] = [],
        sourceCode: String? = nil,
        iconPath: String? = nil,
        screenshots: [String] = [],
        added: Int64? = nil,
        lastUpdated: Int64? = nil,
        versions: [FDroidPackageVersion] = []
    ) {
        self.packageName = packageName
        self.name = name
        self.summary = summary
        self.description = description
        self.license = license
        self.categories = categories
        self.sourceCode = sourceCode
        self.iconPath = iconPath
        self.screenshots = screenshots
        self.added = added
        self.lastUpdated = lastUpdated
        self.versions = versions
    }
}

public struct FDroidPackageVersion: Equatable, Sendable {
    public let packageName: String
    public let versionCode: Int64
    public let versionName: String
    public let apkPath: String
    public let sha256: String
    public let size: Int64
    public let minSdkVersion: Int?
    public let targetSdkVersion: Int?
    public let maxSdkVersion: Int?
    /// Uppercase hex digests of APK signing certificates (SHA-256 in v2; normalized uppercase in v1).
    public let signerSha256s: [String]
    /// Empty means architecture-independent (universal).
    public let nativeCode: [String]
    /// Android `uses-permission` names declared in the manifest.
    public let permissions: [String]
    public let added: Int64?
    public let whatsNew: String?

    public init(
        packageName: String,
        versionCode: Int64,
        versionName: String,
        apkPath: String,
        sha256: String,
        size: Int64,
        minSdkVersion: Int? = nil,
        targetSdkVersion: Int? = nil,
        maxSdkVersion: Int? = nil,
        signerSha256s: [String] = [],
        nativeCode: [String] = [],
        permissions: [String] = [],
        added: Int64? = nil,
        whatsNew: String? = nil
    ) {
        self.packageName = packageName
        self.versionCode = versionCode
        self.versionName = versionName
        self.apkPath = apkPath
        self.sha256 = sha256
        self.size = size
        self.minSdkVersion = minSdkVersion
        self.targetSdkVersion = targetSdkVersion
        self.maxSdkVersion = maxSdkVersion
        self.signerSha256s = signerSha256s
        self.nativeCode = nativeCode
        self.permissions = permissions
        self.added = added
        self.whatsNew = whatsNew
    }
}

/// Resolves localized F-Droid string maps (`{"en-US": "...", ...}`) using preferred locale fallbacks.
public enum FDroidLocalization {
    public static func resolve(
        _ map: [String: String]?,
        preferredLocales: [String] = ["en-US", "en"],
        fallback: String = ""
    ) -> String {
        guard let map, !map.isEmpty else { return fallback }
        for locale in preferredLocales {
            if let value = map[locale], !value.isEmpty {
                return value
            }
        }
        if let firstKey = map.keys.sorted().first, let value = map[firstKey] {
            return value
        }
        return fallback
    }
}
