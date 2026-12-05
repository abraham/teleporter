import Foundation

public enum FDroidIndexV1Parser {
    public static func parse(data: Data) throws -> FDroidRepositoryIndex {
        let raw: RawIndexV1
        do {
            raw = try JSONDecoder().decode(RawIndexV1.self, from: data)
        } catch {
            throw FDroidError.decodingFailed("index-v1.json decode failed: \(error.localizedDescription)")
        }

        let appMetaByPackage = Dictionary(
            uniqueKeysWithValues: raw.apps.map { ($0.packageName, $0) }
        )

        var apps: [String: FDroidApp] = [:]
        apps.reserveCapacity(max(raw.apps.count, raw.packages.count))

        let allPackageNames = Set(appMetaByPackage.keys).union(raw.packages.keys)
        for packageName in allPackageNames {
            let meta = appMetaByPackage[packageName]
            let rawVersions = raw.packages[packageName] ?? []

            let versions: [FDroidPackageVersion] = rawVersions
                .compactMap { v -> FDroidPackageVersion? in
                    // Only accept SHA-256 hashes (reject legacy MD5/SHA1-only entries).
                    if let hashType = v.hashType, hashType.lowercased() != "sha256" {
                        return nil
                    }
                    let apkPath = v.apkName.hasPrefix("/") ? v.apkName : "/\(v.apkName)"
                    let signers = v.signer.map { [$0.uppercased()] } ?? []
                    let permissions = Self.extractPermissions(v.usesPermission, v.usesPermissionSdk23)
                    return FDroidPackageVersion(
                        packageName: packageName,
                        versionCode: v.versionCode,
                        versionName: v.versionName ?? "",
                        apkPath: apkPath,
                        sha256: v.hash.lowercased(),
                        size: v.size ?? 0,
                        minSdkVersion: v.minSdkVersion,
                        targetSdkVersion: v.targetSdkVersion,
                        maxSdkVersion: v.maxSdkVersion,
                        signerSha256s: signers,
                        nativeCode: v.nativecode ?? [],
                        permissions: permissions,
                        added: v.added,
                        whatsNew: nil
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.versionCode != rhs.versionCode {
                        return lhs.versionCode > rhs.versionCode
                    }
                    return lhs.sha256 < rhs.sha256
                }

            let iconPath = meta?.icon.map { icon in
                icon.hasPrefix("/") ? icon : "/icons-640/\(icon)"
            }
            let screenshots = Self.resolveScreenshots(packageName: packageName, localized: meta?.localized)

            apps[packageName] = FDroidApp(
                packageName: packageName,
                name: meta?.name ?? packageName,
                summary: meta?.summary ?? "",
                description: meta?.description ?? "",
                license: meta?.license,
                categories: meta?.categories ?? [],
                sourceCode: meta?.sourceCode,
                iconPath: iconPath,
                screenshots: screenshots,
                added: meta?.added,
                lastUpdated: meta?.lastUpdated,
                versions: versions
            )
        }

        return FDroidRepositoryIndex(
            format: .v1,
            name: raw.repo.name,
            description: raw.repo.description ?? "",
            address: raw.repo.address,
            timestamp: raw.repo.timestamp,
            apps: apps
        )
    }

    private struct RawIndexV1: Decodable {
        let repo: RawRepo
        let apps: [RawApp]
        let packages: [String: [RawPackageVersion]]
    }

    private struct RawRepo: Decodable {
        let timestamp: Int64
        let name: String
        let address: String
        let description: String?
    }

    private struct RawApp: Decodable {
        let packageName: String
        let name: String?
        let summary: String?
        let description: String?
        let license: String?
        let categories: [String]?
        let sourceCode: String?
        let icon: String?
        let added: Int64?
        let lastUpdated: Int64?
        let localized: [String: RawLocalized]?
    }

    private struct RawLocalized: Decodable {
        let phoneScreenshots: [String]?
    }

    private struct RawPermissionTuple: Decodable {
        let name: String?

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            name = try? container.decode(String.self)
        }
    }

    private struct RawPackageVersion: Decodable {
        let added: Int64?
        let apkName: String
        let hash: String
        let hashType: String?
        let minSdkVersion: Int?
        let targetSdkVersion: Int?
        let maxSdkVersion: Int?
        let nativecode: [String]?
        let signer: String?
        let size: Int64?
        let versionCode: Int64
        let versionName: String?
        let usesPermission: [RawPermissionTuple]?
        let usesPermissionSdk23: [RawPermissionTuple]?

        enum CodingKeys: String, CodingKey {
            case added, apkName, hash, hashType, minSdkVersion, targetSdkVersion, maxSdkVersion
            case nativecode, signer, size, versionCode, versionName
            case usesPermission = "uses-permission"
            case usesPermissionSdk23 = "uses-permission-sdk-23"
        }
    }

    private static func resolveScreenshots(
        packageName: String,
        localized: [String: RawLocalized]?
    ) -> [String] {
        guard let localized, !localized.isEmpty else { return [] }
        for locale in ["en-US", "en"] {
            if let files = localized[locale]?.phoneScreenshots, !files.isEmpty {
                return files.map { "/\(packageName)/\(locale)/phoneScreenshots/\($0)" }
            }
        }
        if let firstKey = localized.keys.sorted().first,
           let files = localized[firstKey]?.phoneScreenshots,
           !files.isEmpty {
            return files.map { "/\(packageName)/\(firstKey)/phoneScreenshots/\($0)" }
        }
        return []
    }

    private static func extractPermissions(
        _ primary: [RawPermissionTuple]?,
        _ sdk23: [RawPermissionTuple]?
    ) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for entry in (primary ?? []) + (sdk23 ?? []) {
            if let name = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty,
               seen.insert(name).inserted {
                result.append(name)
            }
        }
        return result
    }
}
