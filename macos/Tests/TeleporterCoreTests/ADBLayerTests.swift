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
            if args.suffix(3) == ["dumpsys", "package", "packages"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    Package [studio.teleporter.fixtureapp] (abc):
                      versionCode=1 minSdk=29 targetSdk=36
                      versionName=1.0.0
                      initiatingPackageName=com.android.shell
                      signatures=PackageSignatures{1 version:3, signatures:[\(sig)], past signatures:[]}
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
    }
}
