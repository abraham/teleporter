import Foundation
import Testing
@testable import TeleporterCore

@Suite("USB Debugging Onboarding & Error Diagnostic Mapping")
struct USBOnboardingDiagnosticsTests {
    @Test("USBReadinessEvaluator tracks full progression from adbMissing -> noDevice -> unauthorized -> ready")
    func usbReadinessStateProgression() {
        let missing = USBReadinessEvaluator.evaluate(adbPath: nil, devices: [], selectedSerial: nil, properties: nil)
        #expect(missing == .adbMissing)
        let missingSteps = USBReadinessEvaluator.onboardingSteps(for: missing)
        #expect(!missingSteps[0].isCompleted)
        #expect(missingSteps[0].isCurrent)
        #expect(missingSteps[0].commandToCopy == "brew install --cask android-platform-tools")

        let noDevice = USBReadinessEvaluator.evaluate(adbPath: "/opt/homebrew/bin/adb", devices: [], selectedSerial: nil, properties: nil)
        #expect(noDevice == .noDeviceConnected)
        let noDeviceSteps = USBReadinessEvaluator.onboardingSteps(for: noDevice)
        #expect(noDeviceSteps[0].isCompleted)
        #expect(!noDeviceSteps[1].isCompleted)
        #expect(!noDeviceSteps[3].isCompleted)

        let unauthDevice = ADBDevice(serial: "SER1", state: .unauthorized, model: "Pixel_11_Pro_XL")
        let unauth = USBReadinessEvaluator.evaluate(adbPath: "/opt/homebrew/bin/adb", devices: [unauthDevice], selectedSerial: nil, properties: nil)
        #expect(unauth == .unauthorized(unauthDevice))
        let unauthSteps = USBReadinessEvaluator.onboardingSteps(for: unauth)
        #expect(unauthSteps[2].isCompleted)
        #expect(!unauthSteps[3].isCompleted)
        #expect(unauthSteps[3].isCurrent)

        let readyDevice = ADBDevice(serial: "SER1", state: .device, model: "Pixel_11_Pro_XL")
        let props = AndroidDeviceProperties(
            manufacturer: "Google",
            model: "Pixel 11 Pro XL",
            device: "kodiak",
            androidRelease: "17",
            sdkInt: 37,
            supportedABIs: ["arm64-v8a"],
            supported32BitABIs: [],
            isAdvancedProtectionEnabled: true
        )
        let ready = USBReadinessEvaluator.evaluate(adbPath: "/opt/homebrew/bin/adb", devices: [readyDevice], selectedSerial: "SER1", properties: props)
        #expect(ready.isReady)
        #expect(ready.guidance.contains("Advanced Protection"))
        let allDone = USBReadinessEvaluator.onboardingSteps(for: ready).allSatisfy(\.isCompleted)
        #expect(allDone)

        let offlineDev = ADBDevice(serial: "SER2", state: .offline, model: "Pixel")
        #expect(USBReadinessEvaluator.evaluate(adbPath: "/opt/homebrew/bin/adb", devices: [offlineDev], selectedSerial: nil, properties: nil) == .offline(offlineDev))
        let noPermDev = ADBDevice(serial: "SER3", state: .noPermissions, model: "Pixel")
        #expect(USBReadinessEvaluator.evaluate(adbPath: "/opt/homebrew/bin/adb", devices: [noPermDev], selectedSerial: nil, properties: nil) == .noPermissions(noPermDev))
    }

    @Test("ErrorDiagnosticMapper produces actionable recovery actions for signature mismatch, missing ADB, user restriction, and rate limits")
    func errorDiagnosticMapping() {
        let sigMismatch = ErrorDiagnosticMapper.map(
            APKInstallError.installedSignerMismatch(packageName: "com.example.app", installed: ["AAA"], actual: "BBB")
        )
        #expect(sigMismatch.recoveryAction == .uninstallAndReinstall(packageName: "com.example.app"))

        let adbUpdateIncompatible = ErrorDiagnosticMapper.map(
            APKInstallError.adbError(.installFailed(code: .updateIncompatible, rawOutput: "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]")),
            packageName: "com.example.app"
        )
        #expect(adbUpdateIncompatible.recoveryAction == .uninstallAndReinstall(packageName: "com.example.app"))

        let adbMissing = ErrorDiagnosticMapper.map(ADBError.adbNotFound)
        #expect(adbMissing.recoveryAction == .copyCommand(label: "Copy Homebrew Install Command", command: "brew install --cask android-platform-tools"))

        let restricted = ErrorDiagnosticMapper.map(
            ADBError.installFailed(code: .userRestricted, rawOutput: "Failure [INSTALL_FAILED_USER_RESTRICTED]")
        )
        #expect(restricted.recoveryAction == .openUSBSetupGuide)

        let abiDiag = ErrorDiagnosticMapper.map(APKInstallError.abiIncompatible(deviceABIs: ["arm64-v8a"], apkABIs: ["armeabi-v7a"]))
        #expect(abiDiag.title.contains("Architecture"))

        let checksumDiag = ErrorDiagnosticMapper.map(APKInstallError.downloadFailed(.checksumMismatch(expected: "aaa", actual: "bbb")))
        #expect(checksumDiag.title.contains("Checksum"))

        let storageDiag = ErrorDiagnosticMapper.map(ADBError.installFailed(code: .insufficientStorage, rawOutput: ""))
        #expect(storageDiag.title.contains("Storage"))

        let rollback = ErrorDiagnosticMapper.map(FDroidError.timestampRollback(previous: 200, received: 100))
        #expect(rollback.title.contains("Rollback"))

        let jarFail = ErrorDiagnosticMapper.map(FDroidError.jarVerificationFailed(.missingManifest))
        #expect(jarFail.title.contains("Signature"))

        let rateLimited = ErrorDiagnosticMapper.map(GitReleaseError.rateLimited(resetAt: Date(timeIntervalSince1970: 1_800_000_000), message: nil))
        #expect(rateLimited.title.contains("Rate Limit"))
        #expect(!rateLimited.recoverySteps.isEmpty)

        let ghUnauth = ErrorDiagnosticMapper.map(GitReleaseError.unauthorized)
        #expect(ghUnauth.title.contains("Token"))
    }
}
