import Foundation

public enum CompanionSyncError: Error, Equatable, Sendable {
    case companionNotInstalled
    case malformedBundle(String)
    case remoteError(String)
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

/// Transport contract for communicating with Teleporter Companion over USB ADB.
public protocol CompanionSyncTransport: Sendable {
    func ping(serial: String) async throws -> CompanionPingResult?
    func pullConfig(serial: String) async throws -> SyncConfig
    func pushConfig(serial: String, config: SyncConfig) async throws -> String
    func getInstalledPackages(serial: String) async throws -> [InstalledPackageInfo]
}

/// Mac-side client for local USB ADB synchronization with Teleporter Companion
/// via `adb shell content call --uri content://studio.teleporter.companion.sync/config`,
/// with automatic fallback to `adb forward tcp:<ephemeral> localabstract:teleporter_sync`
/// for payloads exceeding 256 KB.
public struct CompanionSyncClient: CompanionSyncTransport {
    public static let companionPackageName = "studio.teleporter.companion"
    public static let contentURI = "content://studio.teleporter.companion.sync/config"
    public static let socketName = "teleporter_sync"
    public static let binderFallbackThresholdBytes = 256 * 1024

    private let executor: any ADBExecuting
    private let socketTransport: any SyncSocketTransport
    private let binderFallbackThresholdBytes: Int

    public init(
        executor: any ADBExecuting = ADBProcessRunner(),
        socketTransport: any SyncSocketTransport = LoopbackSyncSocketTransport(),
        binderFallbackThresholdBytes: Int = CompanionSyncClient.binderFallbackThresholdBytes
    ) {
        self.executor = executor
        self.socketTransport = socketTransport
        self.binderFallbackThresholdBytes = max(1, binderFallbackThresholdBytes)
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

    public func pullConfig(serial: String) async throws -> SyncConfig {
        let encoded: String
        do {
            let bundle = try await call(serial: serial, method: "pullConfig", arg: nil)
            if bundle["useSocketFallback"]?.lowercased() == "true" {
                let response = try await callViaForwardedSocket(
                    serial: serial,
                    socketName: bundle["socketName"] ?? Self.socketName,
                    method: "pullConfig",
                    arg: nil,
                    alreadyStarted: true
                )
                guard let b64 = response.configBase64 else {
                    throw CompanionSyncError.invalidBase64Payload
                }
                encoded = b64
            } else if let b64 = bundle["configBase64"] {
                encoded = b64
            } else {
                throw CompanionSyncError.invalidBase64Payload
            }
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: Self.socketName,
                method: "pullConfig",
                arg: nil,
                alreadyStarted: false
            )
            guard let b64 = response.configBase64 else {
                throw CompanionSyncError.invalidBase64Payload
            }
            encoded = b64
        }

        guard let rawData = ADBContentBundleParser.base64UrlDecode(encoded) else {
            throw CompanionSyncError.invalidBase64Payload
        }
        do {
            return try JSONDecoder().decode(SyncConfig.self, from: rawData)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
    }

    public func pushConfig(serial: String, config: SyncConfig) async throws -> String {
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
                socketName: Self.socketName,
                method: "pushConfig",
                arg: encoded,
                alreadyStarted: false
            )
            return response.appliedUpdatedAt ?? config.updatedAt
        }

        do {
            let bundle = try await call(serial: serial, method: "pushConfig", arg: encoded)
            return bundle["appliedUpdatedAt"] ?? config.updatedAt
        } catch let err where isBinderSizeFailure(err) {
            let response = try await callViaForwardedSocket(
                serial: serial,
                socketName: Self.socketName,
                method: "pushConfig",
                arg: encoded,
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
                    socketName: bundle["socketName"] ?? Self.socketName,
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
                socketName: Self.socketName,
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

    private func call(serial: String, method: String, arg: String?) async throws -> [String: String] {
        var args = [
            "-s", serial, "shell", "content", "call",
            "--uri", Self.contentURI,
            "--method", method,
        ]
        if let arg {
            args.append(contentsOf: ["--arg", arg])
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
            throw CompanionSyncError.remoteError(bundle["error"] ?? "Companion returned ok=false")
        }
        return bundle
    }

    private func callViaForwardedSocket(
        serial: String,
        socketName: String,
        method: String,
        arg: String?,
        alreadyStarted: Bool
    ) async throws -> SyncSocketResponse {
        var resolvedSocketName = socketName
        if !alreadyStarted {
            let startBundle = try await call(serial: serial, method: "startSocketServer", arg: nil)
            if let returnedName = startBundle["socketName"], !returnedName.isEmpty {
                resolvedSocketName = returnedName
            }
        }

        guard resolvedSocketName.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw CompanionSyncError.socketFallbackFailed("Invalid socket name: \(resolvedSocketName)")
        }

        let forwardArgs = ["-s", serial, "forward", "tcp:0", "localabstract:\(resolvedSocketName)"]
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

        do {
            let response = try await socketTransport.exchange(
                port: port,
                request: SyncSocketRequest(method: method, arg: arg)
            )
            await removeForward(serial: serial, port: port)
            guard response.ok else {
                throw CompanionSyncError.remoteError(response.error ?? "Companion socket returned ok=false")
            }
            return response
        } catch {
            await removeForward(serial: serial, port: port)
            throw error
        }
    }

    private func removeForward(serial: String, port: UInt16) async {
        _ = try? await executor.run(arguments: ["-s", serial, "forward", "--remove", "tcp:\(port)"])
    }

    private func isBinderSizeFailure(_ error: Error) -> Bool {
        guard case let CompanionSyncError.adbError(.commandFailed(_, _, stderr)) = error else {
            return false
        }
        return stderr.contains("TransactionTooLargeException")
            || stderr.contains("Argument list too long")
    }
}
