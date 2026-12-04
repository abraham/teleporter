import Foundation

public enum FDroidVersionCompatibility: Equatable, Sendable {
    /// Compatible with the device. Lower `abiRank` means better match (0 = primary device ABI, `Int.max` = universal).
    case compatible(abiRank: Int)
    case incompatibleSDK(minSdk: Int?, maxSdk: Int?, deviceSdk: Int)
    case incompatibleABI(apkABIs: [String], deviceABIs: [String])

    public var isCompatible: Bool {
        if case .compatible = self { return true }
        return false
    }
}

/// Evaluates and selects the best compatible F-Droid APK version for a target Android device
/// (enforcing SDK bounds and strict 64-bit-only ABI rules).
public enum FDroidVersionSelector {
    public static func evaluate(
        _ version: FDroidPackageVersion,
        for device: AndroidDeviceProperties?
    ) -> FDroidVersionCompatibility {
        guard let device else {
            // When no device is connected, rank arm64-v8a > universal > others without hard-rejecting.
            if version.nativeCode.isEmpty {
                return .compatible(abiRank: 1)
            }
            if version.nativeCode.contains(where: { $0.lowercased() == "arm64-v8a" }) {
                return .compatible(abiRank: 0)
            }
            return .compatible(abiRank: 2)
        }

        if device.sdkInt > 0 {
            if let minSdk = version.minSdkVersion, minSdk > device.sdkInt {
                return .incompatibleSDK(minSdk: minSdk, maxSdk: version.maxSdkVersion, deviceSdk: device.sdkInt)
            }
            if let maxSdk = version.maxSdkVersion, maxSdk < device.sdkInt {
                return .incompatibleSDK(minSdk: version.minSdkVersion, maxSdk: maxSdk, deviceSdk: device.sdkInt)
            }
        }

        if version.nativeCode.isEmpty {
            // Architecture-independent / universal APK.
            return .compatible(abiRank: Int.max)
        }

        guard !device.supportedABIs.isEmpty else {
            return .compatible(abiRank: Int.max)
        }

        let normalizedDeviceABIs = device.supportedABIs.map { $0.lowercased() }
        var bestRank: Int?
        for apkABI in version.nativeCode {
            if let idx = normalizedDeviceABIs.firstIndex(of: apkABI.lowercased()) {
                bestRank = min(bestRank ?? idx, idx)
            }
        }

        if let bestRank {
            return .compatible(abiRank: bestRank)
        }
        return .incompatibleABI(apkABIs: version.nativeCode, deviceABIs: device.supportedABIs)
    }

    /// Selects the highest `versionCode` compatible APK, breaking ties by highest-priority device ABI.
    /// When `installed` has known signing certs, optionally restricts candidates to matching signers.
    public static func bestCompatible(
        from versions: [FDroidPackageVersion],
        for device: AndroidDeviceProperties?,
        matchingInstalled installed: InstalledPackageInfo? = nil
    ) -> FDroidPackageVersion? {
        var ranked: [(version: FDroidPackageVersion, abiRank: Int)] = []

        for version in versions {
            guard case let .compatible(abiRank) = evaluate(version, for: device) else {
                continue
            }
            if let installed, !installed.signerSha256s.isEmpty {
                let signerMatches = version.signerSha256s.contains { installed.matchesSigner($0) }
                guard signerMatches else { continue }
            }
            ranked.append((version, abiRank))
        }

        return ranked.sorted { lhs, rhs in
            if lhs.version.versionCode != rhs.version.versionCode {
                return lhs.version.versionCode > rhs.version.versionCode
            }
            if lhs.abiRank != rhs.abiRank {
                return lhs.abiRank < rhs.abiRank
            }
            return lhs.version.sha256 < rhs.version.sha256
        }.first?.version
    }
}
