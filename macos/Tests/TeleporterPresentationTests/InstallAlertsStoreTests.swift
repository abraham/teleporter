import Foundation
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("InstallAlertsStore & TOFU Queue")
struct InstallAlertsStoreTests {
    @Test("SidebarSection provides stable IDs and SF symbols")
    func sidebarSections() {
        #expect(SidebarSection.allCases.count == 5)
        for section in SidebarSection.allCases {
            #expect(section.id == section.rawValue)
            #expect(!section.systemImage.isEmpty)
        }
    }

    @Test("InstallAlertsStore manages banners, diagnostics, and reinstall recovery action handoff")
    func bannersAndDiagnostics() {
        let alerts = InstallAlertsStore()
        alerts.statusMessage = "Working…"
        alerts.errorMessage = "Oops"
        alerts.dismissBanner()
        #expect(alerts.statusMessage == nil)
        #expect(alerts.errorMessage == nil)

        var reinstallRan = false
        let mismatch = APKInstallError.installedSignerMismatch(
            packageName: "com.example.app",
            installed: [String(repeating: "A", count: 64)],
            actual: [String(repeating: "B", count: 64)].first!
        )
        alerts.presentError(mismatch, packageName: "com.example.app", on: DeviceSession(device: ADBDevice(serial: "PIX99", state: .device, model: "Pixel_9"))) {
            reinstallRan = true
        }
        #expect(alerts.activeDiagnostic?.recoveryAction == .uninstallAndReinstall(packageName: "com.example.app"))
        #expect(alerts.diagnosticDeviceName == "Pixel 9")
        #expect(alerts.errorMessage != nil)
        #expect(alerts.statusMessage == nil)

        let pending = alerts.takePendingReinstall()
        #expect(pending?.deviceSerial == "PIX99")
        #expect(pending?.action != nil)
        #expect(alerts.takePendingReinstall() == nil)
        #expect(!reinstallRan)

        alerts.clearDiagnostic()
        #expect(alerts.activeDiagnostic == nil)
    }

    @Test("InstallAlertsStore queues multiple TOFU requests FIFO, resolves approvals/rejections, and cancels cleanly")
    func tofuQueueOrderingAndCancellation() async {
        let alerts = InstallAlertsStore()
        let signer = String(repeating: "A", count: 64)

        // Already-verified decision resolves immediately without prompting.
        let autoApproved = await alerts.requestTOFUApproval(
            displayName: "Verified App",
            decision: .verified(packageName: "com.example.v", signerSha256: signer)
        )
        #expect(autoApproved)
        #expect(alerts.pendingTOFURequest == nil)

        // Two concurrent TOFU requests: first becomes active, second waits in FIFO queue.
        let decision1 = TOFUPinDecision.requiresTOFUConfirmation(
            packageName: "com.example.one", versionName: "1.0", versionCode: 1, signerSha256: signer, signingSchemeVersion: 3
        )
        let decision2 = TOFUPinDecision.requiresTOFUConfirmation(
            packageName: "com.example.two", versionName: "2.0", versionCode: 2, signerSha256: signer, signingSchemeVersion: 3
        )

        let task1 = Task { await alerts.requestTOFUApproval(displayName: "App One", decision: decision1) }
        await Task.yield()
        let task2 = Task { await alerts.requestTOFUApproval(displayName: "App Two", decision: decision2) }
        await Task.yield()

        #expect(alerts.pendingTOFURequest?.packageName == "com.example.one")

        alerts.pendingTOFURequest?.resolve(true)
        #expect(await task1.value == true)
        #expect(alerts.pendingTOFURequest == nil)

        // Promoting surfaces queued request #2.
        alerts.promoteNextTOFURequestIfNeeded()
        #expect(alerts.pendingTOFURequest?.packageName == "com.example.two")

        alerts.pendingTOFURequest?.resolve(false)
        #expect(await task2.value == false)

        // Task cancellation cancels active and queued requests cleanly.
        let task3 = Task { await alerts.requestTOFUApproval(displayName: "App Three", decision: decision1) }
        await Task.yield()
        let task4 = Task { await alerts.requestTOFUApproval(displayName: "App Four", decision: decision2) }
        await Task.yield()

        task4.cancel()
        #expect(await task4.value == false)

        alerts.cancelAllPendingRequests()
        #expect(await task3.value == false)
        #expect(alerts.pendingTOFURequest == nil)
    }
}
