import Foundation
import Synchronization
import Testing
import TeleporterCore
import TeleporterPresentation

@MainActor
@Suite("DeviceStore")
struct DeviceStoreTests {
    @Test("DeviceStore persists preferences, debounces ADB override path, and tracks live devices")
    func adbTrackingAndPreferences() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-devicestore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let memPrefs = InMemoryPreferencesStore()
        let prefs = AppPreferences(store: memPrefs)
        let device = ADBDevice(serial: "PIX001", state: .device, model: "Pixel_11_Pro_XL")

        let adbExec = MockPresentationADBExecutor { args in
            if args.suffix(2) == ["shell", "getprop"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: "[ro.product.manufacturer]: [Google]\n[ro.product.model]: [Pixel 11 Pro XL]\n[ro.build.version.release]: [17]\n[ro.build.version.sdk]: [37]\n[ro.product.cpu.abilist]: [arm64-v8a]\n"
                )
            }
            if args.contains("is-protection-enabled") {
                return ADBProcessResult(exitCode: 0, stdout: "true\n")
            }
            if args.contains("content") && args.contains("ping") {
                return ADBProcessResult(exitCode: 1, stdout: "", stderr: "Could not find provider")
            }
            if args.suffix(4) == ["list", "packages", "-3", "-i"] {
                return ADBProcessResult(exitCode: 0, stdout: "package:org.example.app  installer=null\n")
            }
            if args.suffix(3) == ["dumpsys", "package", "packages"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    Package [org.example.app] (abc):
                      versionCode=5 minSdk=29 targetSdk=36
                      versionName=2.0.0
                      initiatingPackageName=com.android.shell
                    """
                )
            }
            return ADBProcessResult(exitCode: 0, stdout: "Success\n")
        }

        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            preferences: prefs,
            adbExecutor: adbExec,
            deviceTracker: MockPresentationDeviceTracker(snapshots: [[device]])
        )
        let alerts = InstallAlertsStore()
        let store = DeviceStore(
            container: container,
            alerts: alerts,
            adbDebounceInterval: .milliseconds(10),
            autoSyncDebounceInterval: .milliseconds(10)
        )

        #expect(store.resolvedADBPath == "/opt/homebrew/bin/adb")
        #expect(store.activeSupportedABIs == ["arm64-v8a"])

        store.companionRepoSlug = "custom/companion"
        #expect(prefs.companionRepoSlug == "custom/companion")

        store.startMonitoringDevices()
        await PresentationTestFixtures.waitUntil {
            store.connectedDevices == [device] &&
            store.deviceProperties?.sdkInt == 37 &&
            store.installedPackages["org.example.app"]?.versionCode == 5
        }

        #expect(store.connectedDevices == [device])
        #expect(store.selectedDeviceSerial == "PIX001")
        #expect(store.deviceProperties?.sdkInt == 37)
        #expect(store.installedPackages["org.example.app"]?.versionCode == 5)
        #expect(store.usbReadiness.isReady)

        // Selecting an installed package resolves selectedInstalledPackage
        store.selectedInstalledPackageName = "org.example.app"
        #expect(store.selectedInstalledPackage?.versionName == "2.0.0")

        // Changing adbOverridePath persists and updates resolvedADBPath after debounce
        store.adbOverridePath = "/usr/local/bin/custom-adb"
        #expect(prefs.adbOverridePath == "/usr/local/bin/custom-adb")
        await PresentationTestFixtures.waitUntil { store.resolvedADBPath == "/usr/local/bin/custom-adb" }
        #expect(store.resolvedADBPath == "/usr/local/bin/custom-adb")

        // Restarting ADB server delegates through ADBClient.restartServer()
        await store.restartADBServer()
        #expect(adbExec.commands.contains(["kill-server"]))
        #expect(adbExec.commands.contains(["start-server"]))

        store.shutdown()
    }

    @Test("DeviceStore syncs with Companion, handles Companion fast-path installed packages, and resets on tracking error")
    func companionSyncAndErrorPaths() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-devicestore-comp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let remoteConfig = SyncConfig(
            schemaVersion: 1,
            updatedAt: "2026-12-04T20:00:00Z",
            fdroidRepos: [FDroidSyncService.officialRepo],
            gitReleaseApps: [],
            ignoredPackages: ["com.ignored.app"],
            pinnedPackageSources: [:]
        )
        let remoteConfigB64 = ADBContentBundleParser.base64UrlEncode(try JSONEncoder().encode(remoteConfig))
        let installedJSON = """
        [{"packageName":"studio.teleporter.companion","versionCode":1,"versionName":"0.1.0","installerPackageName":null,"initiatingPackageName":"com.android.shell","signerSha256s":[],"pastSignerSha256s":[],"isSystemApp":false,"isUpdatedSystemApp":false,"isDisabled":false}]
        """
        let installedB64 = ADBContentBundleParser.base64UrlEncode(Data(installedJSON.utf8))

        let adbExec = MockPresentationADBExecutor { args in
            if args.suffix(2) == ["shell", "getprop"] {
                return ADBProcessResult(exitCode: 0, stdout: "[ro.build.version.sdk]: [37]\n[ro.product.cpu.abilist]: [arm64-v8a]\n")
            }
            if args.suffix(3) == ["dumpsys", "package", "providers"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    ContentProvider Authorities:
                      [studio.teleporter.companion.sync]:
                        Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
                    """
                )
            }
            if args.suffix(3) == ["dumpsys", "package", "studio.teleporter.companion"] {
                return ADBProcessResult(
                    exitCode: 0,
                    stdout: """
                    Package [studio.teleporter.companion] (abc):
                      versionCode=1 minSdk=29 targetSdk=36
                      versionName=0.1.0
                      initiatingPackageName=com.android.shell
                    """
                )
            }
            if args.contains("ping") {
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, protocolVersion=1, companionVersionCode=1, advancedProtectionEnabled=true}]\n")
            }
            if args.contains("getInstalledPackages") {
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, packagesBase64=\(installedB64)}]\n")
            }
            if args.contains("pullConfig") {
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, configBase64=\(remoteConfigB64)}]\n")
            }
            if args.contains("pushConfig") {
                return ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{ok=true, appliedUpdatedAt=2026-12-04T20:00:00Z}]\n")
            }
            return ADBProcessResult(exitCode: 0, stdout: "Success\n")
        }

        let companionRelease = GitRelease(
            id: "20",
            tagName: "v0.2.0",
            name: "v0.2.0",
            body: "",
            isDraft: false,
            isPrerelease: false,
            publishedAt: nil,
            htmlURL: nil,
            assets: [
                GitReleaseAsset(
                    id: "comp-apk",
                    name: "teleporter-companion-v0.2.0.apk",
                    size: 1000,
                    downloadURL: URL(string: "https://github.com/abraham/teleporter/releases/download/v0.2.0/teleporter-companion-v0.2.0.apk")!
                ),
            ]
        )
        let gitProvider = MockPresentationGitProvider { _, _, _, _, _ in
            .releases([companionRelease], etag: "\"c-etag\"", rateLimit: nil)
        }

        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            gitProvider: gitProvider,
            adbExecutor: adbExec,
            deviceTracker: MockPresentationDeviceTracker(error: ADBError.adbNotFound)
        )
        let alerts = InstallAlertsStore()
        let deviceStore = DeviceStore(
            container: container,
            alerts: alerts,
            adbDebounceInterval: .milliseconds(5),
            autoSyncDebounceInterval: .milliseconds(5)
        )

        var localReloadCount = 0
        deviceStore.onLocalConfigChangedFromCompanion = { localReloadCount += 1 }

        // No device connected -> interactive sync/install open USB onboarding sheet.
        await deviceStore.syncWithCompanion()
        #expect(alerts.showingUSBOnboarding)
        alerts.showingUSBOnboarding = false
        await deviceStore.installOrUpdateCompanionApp()
        #expect(alerts.showingUSBOnboarding)

        // Attach ready device and refresh -> uses Companion fast path, auto-syncs, and checks availability.
        deviceStore.connectedDevices = [ADBDevice(serial: "PIX002", state: .device, model: "Pixel")]
        deviceStore.selectedDeviceSerial = "PIX002"
        await deviceStore.refreshSelectedDeviceDetails()

        #expect(deviceStore.companionPing?.protocolVersion == 1)
        #expect(deviceStore.installedPackages["studio.teleporter.companion"]?.versionName == "0.1.0")
        #expect(localReloadCount >= 1)
        if case .updateAvailable = deviceStore.companionAvailability {
            // Expected
        } else {
            Issue.record("Expected companionAvailability == .updateAvailable, got \(String(describing: deviceStore.companionAvailability))")
        }

        // Interactive Companion sync updates status banner.
        await deviceStore.syncWithCompanion()
        #expect(alerts.statusMessage?.contains("Synced") == true)

        // Device tracker failure clears connected device state cleanly.
        deviceStore.startMonitoringDevices()
        await PresentationTestFixtures.waitUntil { deviceStore.connectedDevices.isEmpty && deviceStore.installedPackages.isEmpty }
        #expect(deviceStore.connectedDevices.isEmpty)
        #expect(deviceStore.installedPackages.isEmpty)

        #expect(deviceStore.companionAvailability == nil)

        deviceStore.shutdown()
    }

    @Test("DeviceStore.installOrUpdateCompanionApp reports install diagnostics and handles device inspection errors")
    func companionInstallErrorAndInspectFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-devicestore-err-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (v1Data, v1Info) = try PresentationTestFixtures.loadAPK("sample-app-v1.apk")
        let apkURL = URL(string: "https://github.com/abraham/teleporter/releases/download/v0.2.0/teleporter-companion-v0.2.0.apk")!
        let companionRelease = GitRelease(
            id: "20",
            tagName: "v0.2.0",
            name: "v0.2.0",
            body: "",
            isDraft: false,
            isPrerelease: false,
            publishedAt: nil,
            htmlURL: nil,
            assets: [
                GitReleaseAsset(id: "comp-apk", name: "teleporter-companion-v0.2.0.apk", size: v1Info.fileSize, downloadURL: apkURL, sha256Digest: v1Info.fileSha256),
            ]
        )

        let adbExec = MockPresentationADBExecutor { _ in
            ADBProcessResult(exitCode: 1, stdout: "", stderr: "error: device offline")
        }
        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            gitProvider: MockPresentationGitProvider { _, _, _, _, _ in
                .releases([companionRelease], etag: nil, rateLimit: nil)
            },
            apkDownloader: MockPresentationAPKDownloader(files: [apkURL: v1Data]),
            adbExecutor: adbExec
        )
        let alerts = InstallAlertsStore()
        let deviceStore = DeviceStore(container: container, alerts: alerts)
        deviceStore.connectedDevices = [ADBDevice(serial: "PIX003", state: .device)]
        deviceStore.selectedDeviceSerial = "PIX003"

        // Inspecting an unresponsive device records an error banner.
        await deviceStore.refreshSelectedDeviceDetails()
        #expect(alerts.errorMessage?.contains("Failed to inspect device") == true)

        // Companion APK with wrong packageName triggers structured error diagnostic before ADB runs.
        await deviceStore.installOrUpdateCompanionApp()
        #expect(alerts.activeDiagnostic != nil)
        #expect(deviceStore.activeInstallStages.isEmpty)
        #expect(!deviceStore.isInstallingCompanion)
    }

    @Test("Every connected phone is inspected and synced, and a change made on one reaches the others")
    func syncsAllConnectedPhones() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let phones = FakePhones(serials: ["PHONE_A", "PHONE_B"])
        let devices = ["PHONE_A", "PHONE_B"].map { ADBDevice(serial: $0, state: .device, model: "Pixel_\($0.suffix(1))") }
        let container = try PresentationTestFixtures.makeContainer(
            tempDir: tempDir,
            adbExecutor: MockPresentationADBExecutor { try phones.respond(to: $0) },
            deviceTracker: MockPresentationDeviceTracker(snapshots: [devices])
        )
        let store = DeviceStore(container: container, alerts: InstallAlertsStore(), autoSyncDebounceInterval: .milliseconds(5))
        store.startMonitoringDevices()
        await PresentationTestFixtures.waitUntil {
            store.readySessions.count == 2 && store.readySessions.allSatisfy { $0.inspectionState.isSuccess && !$0.isLoading }
        }

        // The phone that is not selected is ready to show without waiting.
        #expect(store.selectedDeviceSerial == "PHONE_A")
        #expect(store.installedPackages.keys.sorted() == ["org.example.phone.a"])
        store.selectedDeviceSerial = "PHONE_B"
        #expect(store.installedPackages.keys.sorted() == ["org.example.phone.b"])

        // Finish the refresh that selecting it started, so only the sync below can bring it the change.
        await store.refresh(try #require(store.activeSession))
        phones.ignore("com.example.noisy", on: "PHONE_A")
        await store.refresh(try #require(store.readySession(serial: "PHONE_A")))
        await PresentationTestFixtures.waitUntil { phones.ignoredPackages(on: "PHONE_B") == ["com.example.noisy"] }
        #expect(phones.ignoredPackages(on: "PHONE_B") == ["com.example.noisy"])
        #expect(try await container.store.listIgnoredPackages() == ["com.example.noisy"])

        // The change must not keep bouncing between the phones.
        let pushes = phones.pushCount
        try await Task.sleep(for: .milliseconds(100))
        #expect(phones.pushCount == pushes)
        store.shutdown()
    }

    @Test("A reused serial number from a different phone starts a new session")
    func reusedSerialNumber() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("teleporter-serial-\(UUID().uuidString)")
        let store = DeviceStore(container: try PresentationTestFixtures.makeContainer(tempDir: tempDir), alerts: InstallAlertsStore())
        store.connectedDevices = [ADBDevice(serial: "192.168.1.5:5555", state: .device, model: "Pixel_9")]
        let first = try #require(store.activeSession)

        store.connectedDevices = [ADBDevice(serial: "192.168.1.5:5555", state: .offline)]
        #expect(store.activeSession == nil)
        store.connectedDevices = [ADBDevice(serial: "192.168.1.5:5555", state: .device, model: "Pixel_9")]
        #expect(store.activeSession === first)

        store.connectedDevices = [ADBDevice(serial: "192.168.1.5:5555", state: .device, model: "Galaxy_S26")]
        #expect(store.activeSession !== first)
        store.shutdown()
    }
}

/// Phones running Teleporter Companion, each with one app and its own settings.
private final class FakePhones: Sendable {
    private struct State {
        var configs: [String: SyncConfig]
        var pushCount = 0
    }

    private let state: Mutex<State>

    init(serials: [String]) {
        let config = SyncConfig(updatedAt: "2026-12-01T00:00:00Z", fdroidRepos: [], gitReleaseApps: [], ignoredPackages: [], pinnedPackageSources: [:])
        state = Mutex(State(configs: Dictionary(uniqueKeysWithValues: serials.map { ($0, config) })))
    }

    var pushCount: Int { state.withLock { $0.pushCount } }

    func ignoredPackages(on serial: String) -> [String]? {
        state.withLock { $0.configs[serial]?.ignoredPackages }
    }

    func ignore(_ packageName: String, on serial: String) {
        state.withLock {
            $0.configs[serial]?.ignoredPackages.append(packageName)
            $0.configs[serial]?.updatedAt = "2026-12-02T00:00:00Z"
        }
    }

    func respond(to args: [String]) throws -> ADBProcessResult {
        guard args.first == "-s", args.count > 2 else { return ADBProcessResult(exitCode: 0, stdout: "") }
        let serial = args[1]
        let command = args.dropFirst(2).joined(separator: " ")
        func bundle(_ content: String) -> ADBProcessResult {
            ADBProcessResult(exitCode: 0, stdout: "Result: Bundle[{\(content)}]\n")
        }
        if command == "shell getprop" {
            return ADBProcessResult(exitCode: 0, stdout: "[ro.build.version.sdk]: [36]\n[ro.product.cpu.abilist]: [arm64-v8a]\n")
        }
        if command.hasSuffix("dumpsys package providers") {
            return ADBProcessResult(exitCode: 0, stdout: """
            ContentProvider Authorities:
              [studio.teleporter.companion.sync]:
                Provider{abc123 studio.teleporter.companion/.sync.SyncContentProvider}
            """)
        }
        if command.hasSuffix("dumpsys package studio.teleporter.companion") {
            return ADBProcessResult(exitCode: 0, stdout: """
            Package [studio.teleporter.companion] (abc):
              versionCode=1 minSdk=29 targetSdk=36
              versionName=0.1.0
            """)
        }
        if command.contains("ping") {
            return bundle("ok=true, protocolVersion=1, companionVersionCode=1, advancedProtectionEnabled=false")
        }
        if command.contains("getInstalledPackages") {
            let name = "org.example.phone.\(serial.suffix(1).lowercased())"
            let json = #"[{"packageName":"\#(name)","versionCode":1,"versionName":"1.0","signerSha256s":[],"pastSignerSha256s":[],"isSystemApp":false,"isUpdatedSystemApp":false,"isDisabled":false}]"#
            return bundle("ok=true, packagesBase64=\(ADBContentBundleParser.base64UrlEncode(Data(json.utf8)))")
        }
        if command.contains("pullConfig") {
            let config = state.withLock { $0.configs[serial] }
            return bundle("ok=true, configBase64=\(ADBContentBundleParser.base64UrlEncode(try JSONEncoder().encode(config)))")
        }
        if command.contains("pushConfig"), let position = args.firstIndex(of: "--arg") {
            var base64 = args[position + 1].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            let config = try JSONDecoder().decode(SyncConfig.self, from: Data(base64Encoded: base64) ?? Data())
            state.withLock {
                $0.configs[serial] = config
                $0.pushCount += 1
            }
            return bundle("ok=true, appliedUpdatedAt=\(config.updatedAt)")
        }
        return ADBProcessResult(exitCode: 0, stdout: "Success\n")
    }
}
