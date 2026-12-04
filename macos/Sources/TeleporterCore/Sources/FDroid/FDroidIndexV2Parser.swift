import Foundation

public enum FDroidIndexV2Parser {
    public static func parse(data: Data) throws -> FDroidRepositoryIndex {
        let raw: RawIndexV2
        do {
            raw = try JSONDecoder().decode(RawIndexV2.self, from: data)
        } catch {
            throw FDroidError.decodingFailed("index-v2.json decode failed: \(error.localizedDescription)")
        }

        var apps: [String: FDroidApp] = [:]
        apps.reserveCapacity(raw.packages.count)

        for (packageName, rawPkg) in raw.packages {
            let meta = rawPkg.metadata
            let versions: [FDroidPackageVersion] = (rawPkg.versions ?? [:]).values
                .map { v in
                    let normalizedSigners = (v.manifest.signer?.sha256 ?? [])
                        .map { $0.uppercased() }
                    return FDroidPackageVersion(
                        packageName: packageName,
                        versionCode: v.manifest.versionCode,
                        versionName: v.manifest.versionName ?? "",
                        apkPath: v.file.name,
                        sha256: v.file.sha256.lowercased(),
                        size: v.file.size,
                        minSdkVersion: v.manifest.usesSdk?.minSdkVersion,
                        targetSdkVersion: v.manifest.usesSdk?.targetSdkVersion,
                        maxSdkVersion: v.manifest.maxSdkVersion,
                        signerSha256s: normalizedSigners,
                        nativeCode: v.manifest.nativecode ?? [],
                        added: v.added,
                        whatsNew: v.whatsNew.map { FDroidLocalization.resolve($0) }
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.versionCode != rhs.versionCode {
                        return lhs.versionCode > rhs.versionCode
                    }
                    return lhs.sha256 < rhs.sha256
                }

            let iconPath = meta.icon.flatMap { iconMap -> String? in
                let pathMap = iconMap.mapValues(\.name)
                let resolved = FDroidLocalization.resolve(pathMap)
                return resolved.isEmpty ? nil : resolved
            }

            apps[packageName] = FDroidApp(
                packageName: packageName,
                name: FDroidLocalization.resolve(meta.name, fallback: packageName),
                summary: FDroidLocalization.resolve(meta.summary),
                description: FDroidLocalization.resolve(meta.description),
                license: meta.license,
                categories: meta.categories ?? [],
                sourceCode: meta.sourceCode,
                iconPath: iconPath,
                added: meta.added,
                lastUpdated: meta.lastUpdated,
                versions: versions
            )
        }

        return FDroidRepositoryIndex(
            format: .v2,
            name: FDroidLocalization.resolve(raw.repo.name, fallback: raw.repo.address),
            description: FDroidLocalization.resolve(raw.repo.description),
            address: raw.repo.address,
            timestamp: raw.repo.timestamp,
            apps: apps
        )
    }

    private struct RawIndexV2: Decodable {
        let repo: RawRepo
        let packages: [String: RawPackage]
    }

    private struct RawRepo: Decodable {
        let name: [String: String]?
        let description: [String: String]?
        let address: String
        let timestamp: Int64
    }

    private struct RawPackage: Decodable {
        let metadata: RawMetadata
        let versions: [String: RawVersion]?
    }

    private struct RawMetadata: Decodable {
        let added: Int64?
        let lastUpdated: Int64?
        let name: [String: String]?
        let summary: [String: String]?
        let description: [String: String]?
        let license: String?
        let categories: [String]?
        let sourceCode: String?
        let icon: [String: RawIconFile]?
    }

    private struct RawIconFile: Decodable {
        let name: String
    }

    private struct RawVersion: Decodable {
        let added: Int64?
        let file: RawFile
        let manifest: RawManifest
        let whatsNew: [String: String]?
    }

    private struct RawFile: Decodable {
        let name: String
        let sha256: String
        let size: Int64
    }

    private struct RawManifest: Decodable {
        let versionName: String?
        let versionCode: Int64
        let usesSdk: RawUsesSdk?
        let maxSdkVersion: Int?
        let signer: RawSigner?
        let nativecode: [String]?
    }

    private struct RawUsesSdk: Decodable {
        let minSdkVersion: Int?
        let targetSdkVersion: Int?
    }

    private struct RawSigner: Decodable {
        let sha256: [String]?
    }
}
