import Foundation
import Testing
@testable import TeleporterCore

private final class MockADBExecutor: ADBExecuting, @unchecked Sendable {
    private let handler: ([String]) -> ADBProcessResult
    private(set) var recordedCommands: [[String]] = []

    init(handler: @escaping ([String]) -> ADBProcessResult) {
        self.handler = handler
    }

    func run(arguments: [String]) async throws -> ADBProcessResult {
        recordedCommands.append(arguments)
        return handler(arguments)
    }
}

@Suite("ADB Locator, Parsers & Client")
struct ADBLayerTests {
    @Test("ADBParsers parses devices -l and track-devices frames across all device states")
    func parseDevicesList() {
        let output = """
        List of devices attached
        67120DLDV004EF         device usb:17825792X product:kodiak model:Pixel_11_Pro_XL device:kodiak transport_id:3
        ABC12345               unauthorized usb:1-2 transport_id:4
        DEF67890               offline
        GHI11111               no permissions (user in plugdev group; are your udev rules wrong?) usb:1-3
        """

        let devices = ADBParsers.parseDevicesList(output)
        #expect(devices.count == 4)

        #expect(devices[0].serial == "67120DLDV004EF")
        #expect(devices[0].state == .device)
        #expect(devices[0].state.isReady)
        #expect(devices[0].model == "Pixel_11_Pro_XL")
        #expect(devices[0].displayName == "Pixel 11 Pro XL")
        #expect(devices[0].transportId == "3")

        #expect(devices[1].state == .unauthorized)
        #expect(!devices[1].state.isReady)
        #expect(devices[2].state == .offline)
        #expect(devices[3].state == .noPermissions)
    }

    @Test("ADBParsers parses Android 17 Pixel getprop output including 64-bit-only ABI and AAPM")
    func parseDeviceProperties() {
        let getprop = """
        [ro.product.manufacturer]: [Google]
        [ro.product.model]: [Pixel 11 Pro XL]
        [ro.product.device]: [kodiak]
        [ro.build.version.release]: [17]
        [ro.build.version.sdk]: [37]
        [ro.build.version.sdk_full]: [37.2]
        [ro.build.version.security_patch]: [2026-12-05]
        [ro.product.cpu.abilist]: [arm64-v8a]
        [ro.product.cpu.abilist32]: []
        """

        let parsedMap = ADBParsers.parseGetProp(getprop)
        let props = ADBParsers.parseDeviceProperties(from: parsedMap, advancedProtectionOutput: "true\n")

        #expect(props.manufacturer == "Google")
        #expect(props.model == "Pixel 11 Pro XL")
        #expect(props.device == "kodiak")
        #expect(props.androidRelease == "17")
        #expect(props.sdkInt == 37)
        #expect(props.sdkFull == "37.2")
        #expect(props.securityPatch == "2026-12-05")
        #expect(props.supportedABIs == ["arm64-v8a"])
        #expect(props.supported32BitABIs.isEmpty)
        #expect(props.is64BitOnly)
        #expect(props.isAdvancedProtectionEnabled == true)
    }

    @Test("ADBParsers parses Android 17 dumpsys package SHA-256 signatures, past signatures, and ignores hidden factory stanzas")
    func parseDumpsysPackagesWithRotation() {
        let currentSig = "7CE83C1B71F3D572FED04C8D40C5CB10FF75E6D87D9DF6FBD53F0468C2905053"
        let pastSig = "F0FD6C5B410F25CB25C3B53346C8972FAE30F8EE7411DF910480AD6B2D60DB83"
        let openCalcSig = "8C665588447D26AEB150E7F3FDC8417C0F44BFE30BC165DAFD4C6176055DC54D"

        let dumpsys = """
        Packages:
          Package [com.darkempire78.opencalculator] (a1b2c3):
            versionCode=53 minSdk=21 targetSdk=34
            versionName=3.2.0
            apkSigningVersion=3
            flags=[ HAS_CODE ALLOW_CLEAR_USER_DATA ]
            installerPackageName=null
            initiatingPackageName=com.android.shell
            packageSource=1
            signatures=PackageSignatures{e3ccac version:3, signatures:[\(openCalcSig)], past signatures:[]}
          Package [com.android.vending] (d4e5f6):
            versionCode=85471140 minSdk=34 targetSdk=37
            versionName=54.7.11
            apkSigningVersion=3
            flags=[ SYSTEM HAS_CODE UPDATED_SYSTEM_APP ]
            installerPackageName=com.android.vending
            initiatingPackageName=com.android.vending
            signatures=PackageSignatures{d33388b version:3, signatures:[\(currentSig)], past signatures:[\(pastSig) flags: 17, \(currentSig) flags: 17]}
          Package [org.legacy.android13] (111222):
            versionCode=10 minSdk=26 targetSdk=33
            versionName=1.0
            signatures=PackageSignatures{9999 version:2, signatures:[a1b2c3d4], past signatures:[]}

        Hidden system packages:
          Package [com.android.vending] (oldfactory):
            versionCode=85305130 minSdk=31 targetSdk=37
            versionName=53.0.51
            apkSigningVersion=0
        """

        let parsed = ADBParsers.parseDumpsysPackages(dumpsys)
        #expect(parsed.count == 3)

        let openCalc = try! #require(parsed["com.darkempire78.opencalculator"])
        #expect(openCalc.versionCode == 53)
        #expect(openCalc.versionName == "3.2.0")
        #expect(openCalc.installerPackageName == nil)
        #expect(openCalc.initiatingPackageName == "com.android.shell")
        #expect(openCalc.isADBSideloaded)
        #expect(openCalc.packageSource == 1)
        #expect(openCalc.signingSchemeVersion == 3)
        #expect(openCalc.signerSha256s == [openCalcSig])
        #expect(openCalc.matchesSigner(openCalcSig.lowercased()))

        let vending = try! #require(parsed["com.android.vending"])
        // Must keep active updated stanza (85471140), not Hidden system packages stanza (85305130).
        #expect(vending.versionCode == 85_471_140)
        #expect(vending.isSystemApp)
        #expect(vending.isUpdatedSystemApp)
        #expect(vending.signerSha256s == [currentSig])
        #expect(vending.pastSignerSha256s == [pastSig])
        #expect(vending.matchesSigner(pastSig))

        // Legacy 8-char Java hashCode is ignored rather than treated as a SHA-256 fingerprint.
        let legacy = try! #require(parsed["org.legacy.android13"])
        #expect(legacy.signerSha256s.isEmpty)
    }

    @Test("ADBParsers maps INSTALL_FAILED error codes and PackageNameValidator blocks injection")
    func installErrorsAndPackageValidation() throws {
        #expect(ADBParsers.parseInstallFailure("adb: failed to install foo.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Signatures do not match]") == .updateIncompatible)
        #expect(ADBParsers.parseInstallFailure("Failure [INSTALL_FAILED_USER_RESTRICTED: Install canceled by user]") == .userRestricted)
        #expect(ADBParsers.parseInstallFailure("Failure [INSTALL_FAILED_VERIFICATION_FAILURE]") == .verificationFailure)
        #expect(ADBParsers.parseInstallFailure("Failure [INSTALL_FAILED_NO_MATCHING_ABIS: Failed to extract native libraries]") == .abiIncompatible)
        #expect(ADBParsers.parseInstallFailure("Performing Streamed Install\nSuccess\n") == nil)

        try PackageNameValidator.validate("studio.teleporter.companion")
        try PackageNameValidator.validate("com.darkempire78.opencalculator")
        #expect(throws: ADBError.self) {
            try PackageNameValidator.validate("com.bad; rm -rf /")
        }
        #expect(throws: ADBError.self) {
            try PackageNameValidator.validate("singleword")
        }
    }

    @Test("ADBClient inspects device, lists installed packages, and handles install success & failure")
    func adbClientEndToEndWithMockExecutor() async throws {
        let sig = String(repeating: "A", count: 64)
        let executor = MockADBExecutor { args in
            if args == ["devices", "-l"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "List of devices attached\n67120DLDV004EF device model:Pixel_11_Pro_XL\n"
                )
            }
            if args.suffix(2) == ["shell", "getprop"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "[ro.product.manufacturer]: [Google]\n[ro.product.model]: [Pixel 11 Pro XL]\n[ro.build.version.sdk]: [37]\n[ro.product.cpu.abilist]: [arm64-v8a]\n[ro.product.cpu.abilist32]: []\n"
                )
            }
            if args.contains("is-protection-enabled") {
                return ADBProcessResult(exitCode: 0, stdout: "true\n")
            }
            if args.suffix(4) == ["list", "packages", "-3", "-i"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "package:studio.teleporter.fixtureapp  installer=null\n"
                )
            }
            if args.suffix(3) == ["dumpsys", "package", "packages"]
                || args.suffix(3) == ["dumpsys", "package", "studio.teleporter.fixtureapp"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    Package [studio.teleporter.fixtureapp] (abc):
                      versionCode=1 minSdk=29 targetSdk=36
                      versionName=1.0.0
                      initiatingPackageName=com.android.shell
                      signatures=PackageSignatures{1 version:3, signatures:[\(sig)], past signatures:[]}
                      User 0: ceDataInode=12 installed=true hidden=false enabled=3
                    """
                )
            }
            if args.contains("install") {
                if args.last?.hasSuffix("bad.apk") == true {
                    return ADBProcessResult(
                        exitCode: 1,
                        stdout: "Performing Streamed Install",
                        stderr: "adb: failed to install bad.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]"
                    )
                }
                return ADBProcessResult(exitCode: 0, stdout: "Performing Streamed Install\nSuccess\n")
            }
            return ADBProcessResult(exitCode: 0, stdout: "Success\n")
        }

        let client = ADBClient(executor: executor)
        let devices = try await client.listDevices()
        #expect(devices.count == 1)
        #expect(devices[0].serial == "67120DLDV004EF")

        let props = try await client.readDeviceProperties(serial: "67120DLDV004EF")
        #expect(props.is64BitOnly)
        #expect(props.isAdvancedProtectionEnabled == true)

        let packages = try await client.listInstalledThirdPartyPackages(serial: "67120DLDV004EF")
        #expect(packages.count == 1)
        #expect(packages[0].packageName == "studio.teleporter.fixtureapp")
        #expect(packages[0].isADBSideloaded)
        #expect(packages[0].isDisabled)
        #expect(packages[0].signerSha256s == [sig])

        try await client.installAPK(serial: "67120DLDV004EF", apkURL: URL(fileURLWithPath: "/tmp/good.apk"))

        do {
            try await client.installAPK(serial: "67120DLDV004EF", apkURL: URL(fileURLWithPath: "/tmp/bad.apk"))
            Issue.record("Expected installFailed(.updateIncompatible)")
        } catch let error as ADBError {
            guard case .installFailed(code: .updateIncompatible, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        let single = try await client.inspectPackage(serial: "67120DLDV004EF", packageName: "studio.teleporter.fixtureapp")
        #expect(single?.versionCode == 1)

        try await client.uninstallPackage(serial: "67120DLDV004EF", packageName: "studio.teleporter.fixtureapp")

        await #expect(throws: ADBError.invalidSerial("bad serial; rm")) {
            _ = try await client.readDeviceProperties(serial: "bad serial; rm")
        }
        await #expect(throws: ADBError.invalidPackageName("not_valid")) {
            try await client.uninstallPackage(serial: "67120DLDV004EF", packageName: "not_valid")
        }
    }

    @Test("ADBTrackDevicesFrameDecoder handles empty, split, multi-frame chunks, and malformed headers")
    func trackDevicesFrameDecoder() throws {
        var decoder = ADBTrackDevicesFrameDecoder()

        let frame1Body = "67120DLDV004EF\tdevice model:Pixel_11_Pro_XL\n"
        let frame1 = String(format: "%04x", frame1Body.utf8.count) + frame1Body
        let combined = Data(("0000" + frame1 + "0000").utf8)

        // Feed byte-by-byte to stress partial header & payload boundaries.
        var snapshots: [[ADBDevice]] = []
        for byte in combined {
            snapshots.append(contentsOf: try decoder.feed(Data([byte])))
        }

        #expect(snapshots.count == 3)
        #expect(snapshots[0].isEmpty)
        #expect(snapshots[1].count == 1)
        #expect(snapshots[1][0].serial == "67120DLDV004EF")
        #expect(snapshots[1][0].displayName == "Pixel 11 Pro XL")
        #expect(snapshots[2].isEmpty)

        // Malformed non-hex frame header throws.
        var badDecoder = ADBTrackDevicesFrameDecoder()
        #expect(throws: ADBError.self) {
            _ = try badDecoder.feed(Data("ZZZZ".utf8))
        }
    }

    @Test("ADBProcessRunner drains >256KB stdout without deadlock and ADBDeviceTracker streams live frames")
    func processRunnerAndLiveTrackerWithMockBinary() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-mock-adb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockADB = tempDir.appendingPathComponent("adb")
        let script = """
        #!/bin/sh
        if [ "$1" = "big-output" ]; then
          python3 -c 'import sys; sys.stdout.write("A" * 300000); sys.stderr.write("warn\\n")'
          exit 0
        fi
        if [ "$1" = "fail-cmd" ]; then
          echo "boom" >&2
          exit 42
        fi
        if [ "$1" = "track-devices" ]; then
          printf '0000'
          LINE="SER123 device model:Pixel_11_Pro_XL\\n"
          printf '%04x%s' "${#LINE}" "$LINE"
          exit 0
        fi
        printf 'args:%s\\n' "$*"
        """
        try script.write(to: mockADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockADB.path)

        let runner = ADBProcessRunner(overrideADBPath: mockADB.path)

        let big = try await runner.run(arguments: ["big-output"])
        #expect(big.exitCode == 0)
        #expect(big.stdout.count == 300_000)
        #expect(big.stderr.trimmingCharacters(in: .whitespacesAndNewlines) == "warn")

        let fail = try await runner.run(arguments: ["fail-cmd"])
        #expect(fail.exitCode == 42)
        #expect(fail.stderr.contains("boom"))

        let client = ADBClient(executor: runner, overrideADBPath: mockADB.path)
        var trackedSnapshots: [[ADBDevice]] = []
        for try await devices in client.trackDevices() {
            trackedSnapshots.append(devices)
        }
        #expect(trackedSnapshots.count == 2)
        #expect(trackedSnapshots[0].isEmpty)
        #expect(trackedSnapshots[1].first?.serial == "SER123")
    }

    @Test("ADBProcessRunner honors Swift Task cancellation and per-command timeouts")
    func processRunnerCancellationAndTimeout() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-adb-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockADB = tempDir.appendingPathComponent("adb")
        let script = """
        #!/bin/sh
        exec sleep 30
        """
        try script.write(to: mockADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockADB.path)

        // 1. Swift Task cancellation terminates the child process and throws CancellationError.
        let runner = ADBProcessRunner(overrideADBPath: mockADB.path, timeoutSeconds: 30)
        let running = Task {
            try await runner.run(arguments: ["hang"])
        }
        try await Task.sleep(for: .milliseconds(80))
        running.cancel()

        do {
            _ = try await running.value
            Issue.record("Expected CancellationError when cancelling ADBProcessRunner task")
        } catch is CancellationError {
            // Expected
        }

        // 2. Timeout terminates a hung process and throws ADBError.timedOut.
        let shortTimeoutRunner = ADBProcessRunner(overrideADBPath: mockADB.path, timeoutSeconds: 1)
        await #expect(throws: ADBError.timedOut(arguments: ["hang"], seconds: 1)) {
            _ = try await shortTimeoutRunner.run(arguments: ["hang"])
        }
    }

    @Test("ADBLocator falls back through Android SDK, PATH, and returns nil when missing")
    func adbLocatorFallbacks() {
        let sdkPath = "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb"
        #expect(ADBLocator.locate(overridePath: nil, environment: [:], isExecutable: { $0 == sdkPath }) == sdkPath)

        #expect(ADBLocator.locate(
            overridePath: nil,
            environment: ["PATH": "/custom/a:/custom/b"],
            isExecutable: { $0 == "/custom/b/adb" }
        ) == "/custom/b/adb")

        #expect(ADBLocator.locate(overridePath: nil, environment: ["PATH": "/nonexistent"], isExecutable: { _ in false }) == nil)
    }

    @Test("ADBClient supports injected ADBDeviceTracking and restartServer()")
    func adbClientInjectedTrackerAndRestartServer() async throws {
        struct StubDeviceTracker: ADBDeviceTracking {
            let snapshots: [[ADBDevice]]

            func trackDevices() -> AsyncThrowingStream<[ADBDevice], Error> {
                let snapshots = self.snapshots
                return AsyncThrowingStream { continuation in
                    for snapshot in snapshots {
                        continuation.yield(snapshot)
                    }
                    continuation.finish()
                }
            }
        }

        let mockDevice = ADBDevice(serial: "MOCK001", state: .device, model: "Pixel_11_Pro_XL")
        let executor = MockADBExecutor { args in
            if args == ["kill-server"] {
                // Non-zero kill-server (e.g. daemon not running) must not prevent start-server.
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "cannot connect to daemon")
            }
            return ADBProcessResult(exitCode: 0, stdout: "* daemon started successfully\n")
        }

        let client = ADBClient(
            executor: executor,
            deviceTracker: StubDeviceTracker(snapshots: [[], [mockDevice]])
        )

        var received: [[ADBDevice]] = []
        for try await snapshot in client.trackDevices() {
            received.append(snapshot)
        }
        #expect(received == [[], [mockDevice]])

        try await client.restartServer()
        #expect(executor.recordedCommands == [["kill-server"], ["start-server"]])

        let failingStartExecutor = MockADBExecutor { args in
            if args == ["start-server"] {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "failed to start daemon")
            }
            return ADBProcessResult(exitCode: 0, stdout: "")
        }
        let failingClient = ADBClient(executor: failingStartExecutor)
        await #expect(throws: ADBError.commandFailed(arguments: ["start-server"], exitCode: 1, stderr: "failed to start daemon")) {
            try await failingClient.restartServer()
        }
    }

    @Test("ADBClient handles missing dumpsys entries, generic install failures, and Failure-on-0 uninstalls")
    func adbClientFallbackAndErrorPaths() async throws {
        let executor = MockADBExecutor { args in
            if args.suffix(4) == ["list", "packages", "-3", "-i"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "package:com.example.missing  installer=com.android.vending\n"
                )
            }
            if args.suffix(3) == ["dumpsys", "package", "packages"] {
                return ADBProcessResult(exitCode: 0, stdout: "Packages:\n")
            }
            if args.contains("install") {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "adb: device offline")
            }
            if args.contains("uninstall") {
                return ADBProcessResult(exitCode: 0, stdout: "Failure [DELETE_FAILED_INTERNAL_ERROR]\n")
            }
            return ADBProcessResult(exitCode: 0, stdout: "")
        }

        let client = ADBClient(executor: executor)

        // Package missing from dumpsys falls back to pm list metadata.
        let pkgs = try await client.listInstalledThirdPartyPackages(serial: "SER01")
        #expect(pkgs.count == 1)
        #expect(pkgs[0].packageName == "com.example.missing")
        #expect(pkgs[0].versionCode == 0)
        #expect(pkgs[0].installerPackageName == "com.android.vending")

        // Non-INSTALL_FAILED install error throws .commandFailed.
        do {
            try await client.installAPK(serial: "SER01", apkURL: URL(fileURLWithPath: "/tmp/app.apk"))
            Issue.record("Expected commandFailed for offline install")
        } catch let err as ADBError {
            guard case .commandFailed = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        }

        // Exit code 0 with "Failure" stdout on uninstall throws .commandFailed.
        do {
            try await client.uninstallPackage(serial: "SER01", packageName: "com.example.missing")
            Issue.record("Expected commandFailed for uninstall Failure output")
        } catch let err as ADBError {
            guard case .commandFailed = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        }
    }

    @Test("ADBDeviceTracker propagates malformed frame errors and terminates cleanly on early cancellation")
    func adbDeviceTrackerErrorAndEarlyCancellation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-tracker-err-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Malformed frame header finishes the stream with an error.
        let badADB = tempDir.appendingPathComponent("adb-bad")
        try "#!/bin/sh\nprintf 'ZZZZ'\n".write(to: badADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: badADB.path)

        let badTracker = ADBDeviceTracker(overrideADBPath: badADB.path)
        do {
            for try await _ in badTracker.trackDevices() {}
            Issue.record("Expected malformed frame error")
        } catch is ADBError {
            // Expected
        }

        // 2. Early consumer break triggers stream termination and stops the child process.
        let longADB = tempDir.appendingPathComponent("adb-long")
        try "#!/bin/sh\nprintf '0000'\nexec sleep 30\n".write(to: longADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: longADB.path)

        let longTracker = ADBDeviceTracker(overrideADBPath: longADB.path)
        var snapshotCount = 0
        for try await snapshot in longTracker.trackDevices() {
            #expect(snapshot.isEmpty)
            snapshotCount += 1
            break
        }
        #expect(snapshotCount == 1)
    }
}
