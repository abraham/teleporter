import Foundation

public enum DetectedAPKABI: String, Equatable, Sendable {
    case arm64v8a = "arm64-v8a"
    case armeabiV7a = "armeabi-v7a"
    case x86_64 = "x86_64"
    case x86 = "x86"
    case universal = "universal"
}

public struct RankedAPKAsset: Equatable, Sendable {
    public let asset: GitReleaseAsset
    public let detectedABI: DetectedAPKABI
    public let isDebugBuild: Bool
    public let score: Int
}

/// Filters and ranks `.apk` release assets for a target Android device's supported ABIs
/// and optional user-configured regex filter.
public enum APKAssetResolver {
    public static func rankedCandidates(
        from assets: [GitReleaseAsset],
        supportedABIs: [String],
        assetFilterRegex: String? = nil
    ) throws -> [RankedAPKAsset] {
        var candidates = assets.filter(\.isAPK)

        if let pattern = assetFilterRegex, !pattern.isEmpty {
            let regex: NSRegularExpression
            do {
                regex = try NSRegularExpression(pattern: pattern)
            } catch {
                throw GitReleaseError.invalidAssetFilterRegex("\(pattern): \(error.localizedDescription)")
            }
            candidates = candidates.filter { asset in
                let range = NSRange(asset.name.startIndex..<asset.name.endIndex, in: asset.name)
                return regex.firstMatch(in: asset.name, range: range) != nil
            }
        }

        let normalizedABIs = supportedABIs.map { $0.lowercased() }
        let abiPriority = Dictionary(
            uniqueKeysWithValues: normalizedABIs.enumerated().map { ($0.element, $0.offset) }
        )

        var ranked: [RankedAPKAsset] = []
        for asset in candidates {
            let detected = detectABI(in: asset.name)
            let isDebug = isDebugAsset(asset.name)

            // Strictly exclude ABI-specific APKs not supported by the device
            // (critical for 64-bit-only phones like Pixel 11 Pro XL where abilist32 is empty).
            let baseScore: Int
            if detected == .universal {
                baseScore = 500
            } else if let priorityIndex = abiPriority[detected.rawValue.lowercased()] {
                // Higher score for higher-priority device ABI (e.g., arm64-v8a at index 0 -> 1000).
                baseScore = 1000 - (priorityIndex * 100)
            } else {
                continue
            }

            let debugPenalty = isDebug ? -300 : 0
            ranked.append(
                RankedAPKAsset(
                    asset: asset,
                    detectedABI: detected,
                    isDebugBuild: isDebug,
                    score: baseScore + debugPenalty
                )
            )
        }

        return ranked.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.asset.name.localizedCaseInsensitiveCompare(rhs.asset.name) == .orderedAscending
        }
    }

    public static func selectBest(
        from assets: [GitReleaseAsset],
        supportedABIs: [String],
        assetFilterRegex: String? = nil
    ) throws -> GitReleaseAsset? {
        try rankedCandidates(
            from: assets,
            supportedABIs: supportedABIs,
            assetFilterRegex: assetFilterRegex
        ).first?.asset
    }

    public static func detectABI(in filename: String) -> DetectedAPKABI {
        let lower = filename.lowercased()
        let tokens = lower
            .replacingOccurrences(of: ".apk", with: "")
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
        let joined = tokens.joined(separator: "-")

        if joined.contains("arm64-v8a") || tokens.contains("arm64") || tokens.contains("aarch64") || tokens.contains("arm64v8a") {
            return .arm64v8a
        }
        if joined.contains("armeabi-v7a") || tokens.contains("armeabi") || tokens.contains("armv7a") || tokens.contains("armv7") || tokens.contains("arm32") || tokens.contains("armeabiv7a") {
            return .armeabiV7a
        }
        if joined.contains("x86-64") || tokens.contains("x86_64") || tokens.contains("amd64") || tokens.contains("x64") {
            return .x86_64
        }
        if tokens.contains("x86") || tokens.contains("i686") {
            return .x86
        }
        return .universal
    }

    private static func isDebugAsset(_ filename: String) -> Bool {
        let tokens = filename
            .lowercased()
            .replacingOccurrences(of: ".apk", with: "")
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
        return tokens.contains("debug") || tokens.contains("unsigned")
    }
}
