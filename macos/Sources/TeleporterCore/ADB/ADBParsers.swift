import Foundation

/// Pure, deterministic parsers for `adb` outputs (`devices -l`, `track-devices -l`, `getprop`,
/// `pm list packages -3 -i`, `dumpsys package`, and `install` errors).
public enum ADBParsers {
    /// Parses both `adb devices -l` (ignoring the header line) and `adb track-devices -l` payloads.
    public static func parseDevicesList(_ output: String) -> [ADBDevice] {
        var devices: [ADBDevice] = []
        let lines = output.split(whereSeparator: \.isNewline)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("List of devices attached") || line.hasPrefix("*") {
                continue
            }

            // Format: `<serial> <state> [key:value ...]` (note `no permissions` has an embedded space).
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }

            let serial = parts[0]
            let stateToken: String
            let metadataStartIndex: Int
            if parts.count >= 3, parts[1] == "no", parts[2].hasPrefix("permissions") {
                stateToken = "no permissions"
                metadataStartIndex = 3
            } else {
                stateToken = parts[1]
                metadataStartIndex = 2
            }

            var usb: String?
            var product: String?
            var model: String?
            var device: String?
            var transportId: String?

            if metadataStartIndex < parts.count {
                for token in parts[metadataStartIndex...] {
                    guard let colon = token.firstIndex(of: ":") else { continue }
                    let key = String(token[..<colon])
                    let value = String(token[token.index(after: colon)...])
                    switch key {
                    case "usb": usb = value
                    case "product": product = value
                    case "model": model = value
                    case "device": device = value
                    case "transport_id": transportId = value
                    default: break
                    }
                }
            }

            devices.append(
                ADBDevice(
                    serial: serial,
                    state: ADBDeviceState(rawToken: stateToken),
                    usb: usb,
                    product: product,
                    model: model,
                    device: device,
                    transportId: transportId
                )
            )
        }

        return devices
    }

    /// Parses either `key=value` lines or full `getprop` `[key]: [value]` output.
    public static func parseGetProp(_ output: String) -> [String: String] {
        var props: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("["), let sepRange = line.range(of: "]: ["), line.hasSuffix("]") {
                let key = String(line[line.index(after: line.startIndex)..<sepRange.lowerBound])
                let valStart = sepRange.upperBound
                let valEnd = line.index(before: line.endIndex)
                props[key] = String(line[valStart..<valEnd])
            } else if let eqIndex = line.firstIndex(of: "=") {
                let key = String(line[..<eqIndex]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    props[key] = val
                }
            }
        }
        return props
    }

    public static func parseDeviceProperties(
        from props: [String: String],
        advancedProtectionOutput: String? = nil
    ) -> AndroidDeviceProperties {
        let abis = (props["ro.product.cpu.abilist"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let abis32 = (props["ro.product.cpu.abilist32"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let aapmEnabled: Bool? = {
            guard let raw = advancedProtectionOutput?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return nil
            }
            if raw == "true" { return true }
            if raw == "false" { return false }
            return nil
        }()

        return AndroidDeviceProperties(
            manufacturer: props["ro.product.manufacturer"] ?? "",
            model: props["ro.product.model"] ?? "",
            device: props["ro.product.device"] ?? "",
            androidRelease: props["ro.build.version.release"] ?? "",
            sdkInt: Int(props["ro.build.version.sdk"] ?? "") ?? 0,
            sdkFull: nonEmpty(props["ro.build.version.sdk_full"]),
            securityPatch: nonEmpty(props["ro.build.version.security_patch"]),
            supportedABIs: abis,
            supported32BitABIs: abis32,
            isAdvancedProtectionEnabled: aapmEnabled
        )
    }

    /// Parses `adb shell pm list packages -3 -i` output into `[packageName: installerPackageName?]`.
    public static func parseThirdPartyPackages(_ output: String) -> [String: String?] {
        var result: [String: String?] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("package:") else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let first = parts.first else { continue }
            let pkg = String(first.dropFirst("package:".count))
            guard !pkg.isEmpty else { continue }

            var installer: String?
            for token in parts.dropFirst() where token.hasPrefix("installer=") {
                let rawInstaller = String(token.dropFirst("installer=".count))
                installer = (rawInstaller == "null" || rawInstaller.isEmpty) ? nil : rawInstaller
            }
            result[pkg] = installer
        }
        return result
    }

    /// Parses `adb shell dumpsys package packages` or `adb shell dumpsys package <pkg>`.
    ///
    /// Stops before the `Hidden system packages:` section so active updated system apps are never
    /// overwritten by their older factory-image stanzas. Extracts full 64-char SHA-256 signing
    /// certificates and v3 `past signatures` when emitted by Android 16/17+.
    public static func parseDumpsysPackages(
        _ output: String,
        filterPackages: Set<String>? = nil
    ) -> [String: InstalledPackageInfo] {
        var results: [String: InstalledPackageInfo] = [:]

        var currentPkg: String?
        var versionCode: Int64 = 0
        var versionName = ""
        var installerPackageName: String?
        var initiatingPackageName: String?
        var packageSource: Int?
        var signingSchemeVersion: Int?
        var signerSha256s: [String] = []
        var pastSignerSha256s: [String] = []
        var isSystemApp = false
        var isUpdatedSystemApp = false
        var isDisabled = false

        func flushCurrent() {
            guard let pkg = currentPkg else { return }
            if filterPackages == nil || filterPackages!.contains(pkg) {
                // Keep first stanza if a package appears again later (e.g. disabled/factory backup stanza).
                if results[pkg] == nil {
                    results[pkg] = InstalledPackageInfo(
                        packageName: pkg,
                        versionCode: versionCode,
                        versionName: versionName,
                        installerPackageName: installerPackageName,
                        initiatingPackageName: initiatingPackageName,
                        packageSource: packageSource,
                        signingSchemeVersion: signingSchemeVersion,
                        signerSha256s: signerSha256s,
                        pastSignerSha256s: pastSignerSha256s,
                        isSystemApp: isSystemApp,
                        isUpdatedSystemApp: isUpdatedSystemApp,
                        isDisabled: isDisabled
                    )
                }
            }
            currentPkg = nil
        }

        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed == "Hidden system packages:" {
                flushCurrent()
                break
            }

            if trimmed.hasPrefix("Package ["), let closeBracket = trimmed.firstIndex(of: "]") {
                flushCurrent()
                let pkgStart = trimmed.index(trimmed.startIndex, offsetBy: "Package [".count)
                let pkg = String(trimmed[pkgStart..<closeBracket])
                currentPkg = pkg
                versionCode = 0
                versionName = ""
                installerPackageName = nil
                initiatingPackageName = nil
                packageSource = nil
                signingSchemeVersion = nil
                signerSha256s = []
                pastSignerSha256s = []
                isSystemApp = false
                isUpdatedSystemApp = false
                isDisabled = false
                continue
            }

            guard currentPkg != nil else { continue }
            if let filter = filterPackages, !filter.contains(currentPkg!) {
                continue
            }

            if trimmed.hasPrefix("versionCode=") {
                let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first ?? ""
                let valueStr = firstToken.dropFirst("versionCode=".count)
                if let parsed = Int64(valueStr) {
                    versionCode = parsed
                }
            } else if trimmed.hasPrefix("versionName=") {
                versionName = String(trimmed.dropFirst("versionName=".count))
            } else if trimmed.hasPrefix("apkSigningVersion=") {
                signingSchemeVersion = Int(trimmed.dropFirst("apkSigningVersion=".count))
            } else if trimmed.hasPrefix("installerPackageName=") {
                installerPackageName = parseNullableValue(String(trimmed.dropFirst("installerPackageName=".count)))
            } else if trimmed.hasPrefix("initiatingPackageName=") {
                initiatingPackageName = parseNullableValue(String(trimmed.dropFirst("initiatingPackageName=".count)))
            } else if trimmed.hasPrefix("packageSource=") {
                packageSource = Int(trimmed.dropFirst("packageSource=".count))
            } else if trimmed.hasPrefix("flags=[") {
                isSystemApp = trimmed.contains(" SYSTEM ")
                isUpdatedSystemApp = trimmed.contains(" UPDATED_SYSTEM_APP ")
            } else if trimmed.hasPrefix("signatures=PackageSignatures{") {
                let parsed = parsePackageSignaturesLine(trimmed)
                signerSha256s = parsed.current
                pastSignerSha256s = parsed.past
            } else if trimmed.hasPrefix("User 0:") {
                if let enabledState = parseUserEnabledState(trimmed) {
                    // PackageManager.COMPONENT_ENABLED_STATE_DISABLED (2), DISABLED_USER (3), DISABLED_UNTIL_USED (4).
                    isDisabled = enabledState >= 2
                }
            }
        }

        flushCurrent()
        return results
    }

    /// Parses `signatures=PackageSignatures{... version:3, signatures:[HEX...], past signatures:[HEX flags: 17, ...]}`.
    /// Only 64-char SHA-256 hex digests are returned; legacy 8-char Java hashCodes are ignored.
    static func parsePackageSignaturesLine(_ line: String) -> (current: [String], past: [String]) {
        let current = extractBracketedSHA256s(after: "signatures:[", in: line)
        let past = extractBracketedSHA256s(after: "past signatures:[", in: line)
            .filter { !current.contains($0) }
        return (current, past)
    }

    public static func parseInstallFailure(_ output: String) -> ADBInstallErrorCode? {
        guard let range = output.range(of: #"Failure \[([A-Z0-9_]+)"#, options: .regularExpression) else {
            return nil
        }
        let matched = String(output[range])
        let code = String(matched.dropFirst("Failure [".count))

        switch code {
        case "INSTALL_FAILED_UPDATE_INCOMPATIBLE":
            return .updateIncompatible
        case "INSTALL_FAILED_VERSION_DOWNGRADE":
            return .versionDowngrade
        case "INSTALL_FAILED_USER_RESTRICTED":
            return .userRestricted
        case "INSTALL_FAILED_VERIFICATION_FAILURE", "INSTALL_FAILED_VERIFICATION_TIMEOUT":
            return .verificationFailure
        case "INSTALL_FAILED_INSUFFICIENT_STORAGE":
            return .insufficientStorage
        case "INSTALL_FAILED_NO_MATCHING_ABIS":
            return .abiIncompatible
        case "INSTALL_FAILED_OLDER_SDK":
            return .olderSDK
        case "INSTALL_FAILED_ALREADY_EXISTS":
            return .alreadyExists
        default:
            return .unknown(code)
        }
    }

    private static func extractBracketedSHA256s(after marker: String, in line: String) -> [String] {
        guard let startRange = line.range(of: marker) else { return [] }
        let remainder = line[startRange.upperBound...]
        guard let endBracket = remainder.firstIndex(of: "]") else { return [] }
        let content = remainder[..<endBracket]

        var digests: [String] = []
        for rawItem in content.split(separator: ",") {
            let token = rawItem
                .trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: \.isWhitespace)
                .first
                .map(String.init) ?? ""
            if token.count == 64, token.allSatisfy(\.isHexDigit) {
                let upper = token.uppercased()
                if !digests.contains(upper) {
                    digests.append(upper)
                }
            }
        }
        return digests
    }

    private static func parseUserEnabledState(_ line: String) -> Int? {
        for token in line.split(whereSeparator: \.isWhitespace) where token.hasPrefix("enabled=") {
            return Int(token.dropFirst("enabled=".count))
        }
        return nil
    }

    private static func parseNullableValue(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return (trimmed.isEmpty || trimmed == "null") ? nil : trimmed
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
