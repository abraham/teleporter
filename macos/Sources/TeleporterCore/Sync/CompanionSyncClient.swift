import Foundation

public enum CompanionSyncError: Error, Equatable, Sendable {
    case companionNotInstalled
    case untrustedCompanionProvider(String)
    case malformedBundle(String)
    case remoteError(String)
    /// The phone rejected a push because its settings changed after they were pulled.
    case configChangedOnCompanion
    case invalidBase64Payload
    case decodingFailed(String)
    case socketFallbackFailed(String)
    case adbError(ADBError)
}

public struct CompanionPingResult: Equatable, Sendable {
    public let protocolVersion: Int
    public let companionVersionCode: Int64
    public let advancedProtectionEnabled: Bool

    public init(
        protocolVersion: Int,
        companionVersionCode: Int64,
        advancedProtectionEnabled: Bool
    ) {
        self.protocolVersion = protocolVersion
        self.companionVersionCode = companionVersionCode
        self.advancedProtectionEnabled = advancedProtectionEnabled
    }
}

/// Settings pulled from Companion. `revision` is an opaque token identifying that exact content;
/// it is `nil` when Companion predates revision checks.
public struct PulledSyncConfig: Equatable, Sendable {
    public let config: SyncConfig
    public let revision: String?

    public init(config: SyncConfig, revision: String? = nil) {
        self.config = config
        self.revision = revision
    }
}

/// Transport contract for communicating with Teleporter Companion over USB ADB.
public protocol CompanionSyncTransport: Sendable {
    func ping(serial: String) async throws -> CompanionPingResult?
    func pullConfig(serial: String) async throws -> PulledSyncConfig
    /// Throws `CompanionSyncError.configChangedOnCompanion`, leaving the phone untouched, when its settings
    /// no longer match `expectedRevision`. A `nil` revision pushes unconditionally.
    func pushConfig(serial: String, config: SyncConfig, expectedRevision: String?) async throws -> String
    func getInstalledPackages(serial: String) async throws -> [InstalledPackageInfo]
}

/// Mac-side client for local USB ADB synchronization with Teleporter Companion
/// via `adb shell content call --uri content://studio.teleporter.companion.sync/config`,
/// with automatic fallback to an authenticated single-use `adb forward tcp:<ephemeral> localabstract:teleporter_sync_<nonce>`
/// tunnel for payloads exceeding 256 KB.
public struct CompanionSyncClient: CompanionSyncTransport {
    public static let companionPackageName = "studio.teleporter.companion"
    public static let contentAuthority = "studio.teleporter.companion.sync"
    public static let contentURI = "content://studio.teleporter.companion.sync/config"
    public static let socketName = "teleporter_sync"
    public static let binderFallbackThresholdBytes = 256 * 1024

    private let executor: any ADBExecuting
    private let socketTransport: any SyncSocketTransport
    private let binderFallbackThresholdBytes: Int
    private let verifyProviderOwnership: Bool
    private let allowInsecureLoopback: Bool

    public init(
        executor: any ADBExecuting = ADBProcessRunner(),
        socketTransport: any SyncSocketTransport = LoopbackSyncSocketTransport(),
        binderFallbackThresholdBytes: Int = CompanionSyncClient.binderFallbackThresholdBytes,
        verifyProviderOwnership: Bool = true,
        allowInsecureLoopback: Bool = false
    ) {
        self.executor = executor
        self.socketTransport = socketTransport
        self.binderFallbackThresholdBytes = max(1, binderFallbackThresholdBytes)
        self.verifyProviderOwnership = verifyProviderOwnership
        self.allowInsecureLoopback = allowInsecureLoopback
    }

    /// Pings Teleporter Companion over USB ADB. Returns `nil` if Companion is not installed.
    public func ping(serial: String) async throws -> CompanionPingResult? {
        let bundle: [String: String]
        do {
            bundle = try await call(serial: serial, method: "ping", arg: nil)
        } catch CompanionSyncError.companionNotInstalled {
            return nil
        }

        let protocolVersion = Int(bundle["protocolVersion"] ?? "") ?? 1
        let versionCode = Int64(bundle["companionVersionCode"] ?? "") ?? 0
        let aapm = (bundle["advancedProtectionEnabled"]?.lowercased() == "true")

        return CompanionPingResult(
            protocolVersion: protocolVersion,
            companionVersionCode: versionCode,
            advancedProtectionEnabled: aapm
        )
    }

    public func pullConfig(serial: String) async throws -> PulledSyncConfig {
        let encoded: String
        let revision: String?
        do {
            let bundle = try await call(serial: serial, method: "pullConfig", arg: nil)
            if bundle["useSocketFallback"]?.lowercased() == "true" {
                let response = try await callViaForwardedSocket(
                    serial: serial,
                    socketName: bundle["socketName"],
                    sessionToken: bundle["sessionToken"],
                    method: "pullConfig",
                    arg: nil,
                    alreadyStarted: true
                )
                guard let b64 = response.configBase64 else {
                    throw CompanionSyncError.invalidBase64Payload
                }
                encoded = b64
                revision = response.configRevision
            } else if let b64 = bundle["configBase64"] {
                encoded = b64
                revision = bundle["configRevision"]
            } else {
                throw CompanionSyncError.invalidBase64Payload
            }
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: nil,
                sessionToken: nil,
                method: "pullConfig",
                arg: nil,
                alreadyStarted: false
            )
            guard let b64 = response.configBase64 else {
                throw CompanionSyncError.invalidBase64Payload
            }
            encoded = b64
            revision = response.configRevision
        }

        if let revision, !SyncConfigValidator.isValidConfigRevision(revision) {
            throw CompanionSyncError.decodingFailed("Invalid configRevision")
        }
        guard let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
            throw CompanionSyncError.invalidBase64Payload
        }
        do {
            let config = try SyncConfigValidator.decodeAndValidate(
                from: rawData,
                allowInsecureLoopback: allowInsecureLoopback
            )
            return PulledSyncConfig(config: config, revision: revision)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
    }

    public func pushConfig(
        serial: String,
        config: SyncConfig,
        expectedRevision: String? = nil
    ) async throws -> String {
        do {
            try SyncConfigValidator.validate(config, allowInsecureLoopback: allowInsecureLoopback)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(config)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
        let encoded = ADBContentBundleParser.base64UrlEncode(data)

        if encoded.utf8.count > binderFallbackThresholdBytes {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: nil,
                sessionToken: nil,
                method: "pushConfig",
                arg: encoded,
                expectedRevision: expectedRevision,
                alreadyStarted: false
            )
            return response.appliedUpdatedAt ?? config.updatedAt
        }

        do {
            let bundle = try await call(
                serial: serial,
                method: "pushConfig",
                arg: encoded,
                expectedRevision: expectedRevision
            )
            return bundle["appliedUpdatedAt"] ?? config.updatedAt
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: nil,
                sessionToken: nil,
                method: "pushConfig",
                arg: encoded,
                expectedRevision: expectedRevision,
                alreadyStarted: false
            )
            return response.appliedUpdatedAt ?? config.updatedAt
        }
    }

    /// Fast structured installed-package & signing-cert query via Teleporter Companion (<100 ms),
    /// automatically falling back to `adb forward` if the package list exceeds 256 KB.
    public func getInstalledPackages(serial: String) async throws -> [InstalledPackageInfo] {
        let encoded: String
        do {
            let bundle = try await call(serial: serial, method: "getInstalledPackages", arg: nil)
            if bundle["useSocketFallback"]?.lowercased() == "true" {
                let response = try await callViaForwardedSocket(
                    serial: serial,
                    socketName: bundle["socketName"],
                    sessionToken: bundle["sessionToken"],
                    method: "getInstalledPackages",
                    arg: nil,
                    alreadyStarted: true
                )
                guard let b64 = response.packagesBase64 else {
                    throw CompanionSyncError.invalidBase64Payload
                }
                encoded = b64
            } else if let b64 = bundle["packagesBase64"] {
                encoded = b64
            } else {
                throw CompanionSyncError.invalidBase64Payload
            }
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: nil,
                sessionToken: nil,
                method: "getInstalledPackages",
                arg: nil,
                alreadyStarted: false
            )
            guard let b64 = response.packagesBase64 else {
                throw CompanionSyncError.invalidBase64Payload
            }
            encoded = b64
        }

        guard let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
            throw CompanionSyncError.invalidBase64Payload
        }

        struct CompanionInstalledDTO: Decodable {
            let packageName: String
            let versionCode: Int64
            let versionName: String
            let installerPackageName: String?
            let initiatingPackageName: String?
            let signerSha256s: [String]
            let pastSignerSha256s: [String]
            let isSystemApp: Bool
            let isUpdatedSystemApp: Bool
            let isDisabled: Bool?
        }

        do {
            let dtos = try JSONDecoder().decode([CompanionInstalledDTO].self, from: rawData)
            return dtos.map { dto in
                InstalledPackageInfo(
                    packageName: dto.packageName,
                    versionCode: dto.versionCode,
                    versionName: dto.versionName,
                    installerPackageName: dto.installerPackageName,
                    initiatingPackageName: dto.initiatingPackageName,
                    signerSha256s: dto.signerSha256s,
                    pastSignerSha256s: dto.pastSignerSha256s,
                    isSystemApp: dto.isSystemApp,
                    isUpdatedSystemApp: dto.isUpdatedSystemApp,
                    isDisabled: dto.isDisabled ?? false
                )
            }
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
    }

    /// Confirms via Android's PackageManager (`dumpsys package providers`) that
    /// `studio.teleporter.companion.sync` is actually owned by `studio.teleporter.companion`
    /// rather than a rogue third-party provider.
    private func verifyProviderOwner(serial: String) async throws {
        guard verifyProviderOwnership else { return }
        let args = [
            "-s", serial, "shell", "dumpsys", "package", "providers",
        ]
        let result: ADBProcessResult
        do {
            result = try await executor.run(arguments: args)
        } catch let adbErr as ADBError {
            throw CompanionSyncError.adbError(adbErr)
        }

        let combined = [result.stdout, result.stderr].joined(separator: "\n")
        guard result.exitCode == 0 else {
            throw CompanionSyncError.adbError(.commandFailed(arguments: args, exitCode: result.exitCode, stderr: combined))
        }

        guard let ownerPackage = Self.parseResolvedProviderPackage(
            from: result.stdout,
            authority: Self.contentAuthority
        ) else {
            throw CompanionSyncError.companionNotInstalled
        }
        guard ownerPackage == Self.companionPackageName else {
            throw CompanionSyncError.untrustedCompanionProvider(ownerPackage)
        }
    }

    static func parseResolvedProviderPackage(
        from output: String,
        authority: String = CompanionSyncClient.contentAuthority
    ) -> String? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let targetHeader = "[\(authority)]:"
        var foundAuthority = false

        for line in lines {
            if !foundAuthority {
                if line == targetHeader {
                    foundAuthority = true
                }
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]:") {
                break
            }
            // Format: Provider{dac9de9 studio.teleporter.companion/.sync.SyncContentProvider}
            if line.hasPrefix("Provider{"), let closeIdx = line.firstIndex(of: "}") {
                let inner = line[line.index(line.startIndex, offsetBy: "Provider{".count)..<closeIdx]
                let parts = inner.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2 {
                    let component = String(parts[1])
                    if let slashIdx = component.firstIndex(of: "/") {
                        return String(component[..<slashIdx])
                    }
                }
            }
            // Format: applicationInfo=ApplicationInfo{be98f65 studio.teleporter.companion}
            if line.hasPrefix("applicationInfo=ApplicationInfo{"), let closeIdx = line.firstIndex(of: "}") {
                let inner = line[line.index(line.startIndex, offsetBy: "applicationInfo=ApplicationInfo{".count)..<closeIdx]
                let parts = inner.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2 {
                    return String(parts[1])
                }
            }
        }
        return nil
    }

    private func call(
        serial: String,
        method: String,
        arg: String?,
        expectedRevision: String? = nil
    ) async throws -> [String: String] {
        try await verifyProviderOwner(serial: serial)

        var args = [
            "-s", serial, "shell", "content", "call",
            "--uri", Self.contentURI,
            "--method", method,
        ]
        if let arg {
            args.append(contentsOf: ["--arg", arg])
        }
        if let expectedRevision {
            args.append(contentsOf: ["--extra", "expectedRevision:s:\(expectedRevision)"])
        }

        let result: ADBProcessResult
        do {
            result = try await executor.run(arguments: args)
        } catch let adbErr as ADBError {
            throw CompanionSyncError.adbError(adbErr)
        }

        let combined = [result.stdout, result.stderr].joined(separator: "\n")
        if combined.contains("Could not find provider") || combined.contains("Unknown authority") {
            throw CompanionSyncError.companionNotInstalled
        }
        guard result.exitCode == 0 else {
            throw CompanionSyncError.adbError(.commandFailed(arguments: args, exitCode: result.exitCode, stderr: combined))
        }

        let bundle = try ADBContentBundleParser.parse(result.stdout)
        if bundle["ok"]?.lowercased() != "true" {
            throw Self.remoteError(code: bundle["errorCode"], message: bundle["error"] ?? "Companion returned ok=false")
        }
        return bundle
    }

    private func callViaForwardedSocket(
        serial: String,
        socketName: String?,
        sessionToken: String?,
        method: String,
        arg: String?,
        expectedRevision: String? = nil,
        alreadyStarted: Bool
    ) async throws -> SyncSocketResponse {
        var resolvedSocketName = socketName
        var resolvedToken = sessionToken
        if !alreadyStarted {
            let startBundle = try await call(serial: serial, method: "startSocketServer", arg: nil)
            resolvedSocketName = startBundle["socketName"]
            resolvedToken = startBundle["sessionToken"]
        }

        guard let finalSocketName = resolvedSocketName,
              SyncConfigValidator.isValidSocketName(finalSocketName) else {
            throw CompanionSyncError.socketFallbackFailed("Invalid or untrusted socket name: \(resolvedSocketName ?? "nil")")
        }
        guard let finalToken = resolvedToken, !finalToken.isEmpty else {
            throw CompanionSyncError.socketFallbackFailed("Missing sync socket sessionToken")
        }

        let forwardArgs = ["-s", serial, "forward", "tcp:0", "localabstract:\(finalSocketName)"]
        let forwardResult: ADBProcessResult
        do {
            forwardResult = try await executor.run(arguments: forwardArgs)
        } catch let adbErr as ADBError {
            throw CompanionSyncError.adbError(adbErr)
        }
        guard forwardResult.exitCode == 0 else {
            let detail = [forwardResult.stdout, forwardResult.stderr]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CompanionSyncError.socketFallbackFailed("adb forward failed: \(detail)")
        }

        let portString = forwardResult.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init) ?? ""
        guard let port = UInt16(portString), port > 0 else {
            throw CompanionSyncError.socketFallbackFailed("Invalid ephemeral port returned by adb forward: '\(portString)'")
        }

        let response: SyncSocketResponse
        do {
            response = try await socketTransport.exchange(
                port: port,
                request: SyncSocketRequest(
                    method: method,
                    arg: arg,
                    sessionToken: finalToken,
                    expectedRevision: expectedRevision
                )
            )
        } catch {
            await removeForwardDetached(serial: serial, port: port)
            throw error
        }
        await removeForwardDetached(serial: serial, port: port)

        guard response.ok else {
            throw Self.remoteError(
                code: response.errorCode,
                message: response.error ?? "Companion socket returned ok=false"
            )
        }
        guard SyncSocketFraming.tokensMatch(finalToken, response.sessionToken) else {
            throw CompanionSyncError.socketFallbackFailed("Sync socket response failed mutual sessionToken verification")
        }
        return response
    }

    /// Runs `adb forward --remove` in a detached non-cancelled task so task cancellation
    /// never leaks a forwarded loopback port in the local `adb` daemon.
    private func removeForwardDetached(serial: String, port: UInt16) async {
        let exec = executor
        await Task.detached(priority: .utility) {
            _ = try? await exec.run(arguments: ["-s", serial, "forward", "--remove", "tcp:\(port)"])
        }.value
    }

    private static func remoteError(code: String?, message: String) -> CompanionSyncError {
        code == "configChanged" ? .configChangedOnCompanion : .remoteError(message)
    }

    private func isBinderSizeFailure(_ error: Error) -> Bool {
        guard case let CompanionSyncError.adbError(.commandFailed(_, _, stderr)) = error else {
            return false
        }
        return stderr.contains("TransactionTooLargeException")
            || stderr.contains("Argument list too long")
    }
}
