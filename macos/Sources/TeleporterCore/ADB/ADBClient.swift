import Foundation

/// High-level typed client for USB ADB device tracking, property introspection, installed package/cert
/// scanning, and APK installation/uninstallation.
public struct ADBClient: Sendable {
    private let executor: any ADBExecuting
    private let tracker: any ADBDeviceTracking

    public init(
        executor: any ADBExecuting = ADBProcessRunner(),
        overrideADBPath: String? = nil,
        deviceTracker: (any ADBDeviceTracking)? = nil
    ) {
        self.executor = executor
        self.tracker = deviceTracker ?? ADBDeviceTracker(overrideADBPath: overrideADBPath)
    }

    /// Restarts the local ADB daemon (`adb kill-server` followed by `adb start-server`).
    public func restartServer() async throws {
        _ = try? await executor.run(arguments: ["kill-server"])
        _ = try await runChecked(["start-server"])
    }

    public func listDevices() async throws -> [ADBDevice] {
        let result = try await runChecked(["devices", "-l"])
        return ADBParsers.parseDevicesList(result.stdout)
    }

    public func trackDevices() -> AsyncThrowingStream<[ADBDevice], Error> {
        tracker.trackDevices()
    }

    public func readDeviceProperties(serial: String) async throws -> AndroidDeviceProperties {
        try validateSerial(serial)
        let getpropResult = try await runChecked(["-s", serial, "shell", "getprop"])
        let props = ADBParsers.parseGetProp(getpropResult.stdout)

        // Read-only Android 16+ Advanced Protection status (gracefully ignored on older Android versions).
        let aapmResult = try? await executor.run(arguments: [
            "-s", serial, "shell", "cmd", "advanced_protection", "is-protection-enabled",
        ])
        let aapmOutput = (aapmResult?.exitCode == 0) ? aapmResult?.stdout : nil

        return ADBParsers.parseDeviceProperties(from: props, advancedProtectionOutput: aapmOutput)
    }

    /// Inspects all installed third-party packages on the device, returning `versionCode`, `versionName`,
    /// installer/initiating package names, and (on Android 16/17+) full SHA-256 signing certs + `past signatures`.
    public func listInstalledThirdPartyPackages(serial: String) async throws -> [InstalledPackageInfo] {
        try validateSerial(serial)
        let listResult = try await runChecked(["-s", serial, "shell", "pm", "list", "packages", "-3", "-i"])
        let thirdPartyInstallers = ADBParsers.parseThirdPartyPackages(listResult.stdout)
        guard !thirdPartyInstallers.isEmpty else { return [] }

        let targetSet = Set(thirdPartyInstallers.keys)
        let dumpsysResult = try await runChecked(["-s", serial, "shell", "dumpsys", "package", "packages"])
        let parsed = ADBParsers.parseDumpsysPackages(dumpsysResult.stdout, filterPackages: targetSet)

        return targetSet.sorted().map { pkg in
            if let info = parsed[pkg] {
                return info
            }
            return InstalledPackageInfo(
                packageName: pkg,
                versionCode: 0,
                versionName: "",
                installerPackageName: thirdPartyInstallers[pkg] ?? nil
            )
        }
    }

    public func inspectPackage(serial: String, packageName: String) async throws -> InstalledPackageInfo? {
        try validateSerial(serial)
        try PackageNameValidator.validate(packageName)
        let result = try await runChecked(["-s", serial, "shell", "dumpsys", "package", packageName])
        return ADBParsers.parseDumpsysPackages(result.stdout, filterPackages: [packageName])[packageName]
    }

    public func installAPK(
        serial: String,
        apkURL: URL,
        replaceExisting: Bool = true
    ) async throws {
        try validateSerial(serial)
        var args = ["-s", serial, "install"]
        if replaceExisting {
            args.append("-r")
        }
        args.append(apkURL.path)

        let result = try await executor.run(arguments: args)
        let combined = [result.stdout, result.stderr].joined(separator: "\n")

        if let failureCode = ADBParsers.parseInstallFailure(combined) {
            throw ADBError.installFailed(code: failureCode, rawOutput: combined.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard result.exitCode == 0, combined.contains("Success") else {
            throw ADBError.commandFailed(arguments: args, exitCode: result.exitCode, stderr: combined.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    public func uninstallPackage(serial: String, packageName: String) async throws {
        try validateSerial(serial)
        try PackageNameValidator.validate(packageName)
        let args = ["-s", serial, "uninstall", packageName]
        let result = try await runChecked(args)
        let combined = [result.stdout, result.stderr].joined(separator: "\n")
        if combined.contains("Failure") {
            throw ADBError.commandFailed(arguments: args, exitCode: result.exitCode, stderr: combined.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func runChecked(_ arguments: [String]) async throws -> ADBProcessResult {
        let result = try await executor.run(arguments: arguments)
        guard result.exitCode == 0 else {
            throw ADBError.commandFailed(
                arguments: arguments,
                exitCode: result.exitCode,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result
    }

    private func validateSerial(_ serial: String) throws {
        let trimmed = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: #"^[A-Za-z0-9._:-]+$"#, options: .regularExpression) != nil else {
            throw ADBError.invalidSerial(serial)
        }
    }
}
