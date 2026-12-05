import Foundation
import Testing
import zlib
@testable import TeleporterCore

private struct FixtureManifest: Decodable {
    struct FDroidMeta: Decodable {
        let previousTimestamp: Int64
        let currentTimestamp: Int64
        let indexV2Sha256: String
        let diffSha256: String
    }

    struct APKMeta: Decodable {
        let versionCode: Int64
        let versionName: String
        let sha256: String
        let size: Int64
        let signerSha256: String
    }

    let packageName: String
    let repoCertSha256: String
    let signerASha256: String
    let fdroid: FDroidMeta
    let apks: [String: APKMeta]
}

private final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let routes: [String: HTTPResponse]
    private(set) var requestedPaths: [String] = []

    init(routes: [String: HTTPResponse]) {
        self.routes = routes
    }

    func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        let path = url.path
        requestedPaths.append(path)
        if let response = routes[path] {
            return response
        }
        return HTTPResponse(statusCode: 404)
    }
}

@Suite("F-Droid Repository Engine")
struct FDroidEngineTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    private func loadManifest() throws -> FixtureManifest {
        let data = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("fixtures-manifest.json"))
        return try JSONDecoder().decode(FixtureManifest.self, from: data)
    }

    private func loadFixture(_ relativePath: String) throws -> Data {
        try Data(contentsOf: Self.fixturesDir.appendingPathComponent(relativePath))
    }

    @Test("JARVerifier verifies real signed entry.jar and rejects wrong fingerprint")
    func verifyEntryJarAndFingerprint() throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")

        // Verify with colon-separated lowercase fingerprint formatting.
        let formattedFingerprint = stride(from: 0, to: manifest.repoCertSha256.count, by: 2)
            .map { idx -> String in
                let start = manifest.repoCertSha256.index(manifest.repoCertSha256.startIndex, offsetBy: idx)
                let end = manifest.repoCertSha256.index(start, offsetBy: 2)
                return String(manifest.repoCertSha256[start..<end]).lowercased()
            }
            .joined(separator: ":")

        let verified = try JARVerifier.verifyAndExtract(
            jarData: entryJar,
            entryName: "entry.json",
            expectedFingerprintSha256: formattedFingerprint
        )
        #expect(verified.signerFingerprintSha256 == manifest.repoCertSha256)

        let entry = try JSONDecoder().decode(FDroidEntry.self, from: verified.data)
        #expect(entry.timestamp == manifest.fdroid.currentTimestamp)
        #expect(entry.index.sha256 == manifest.fdroid.indexV2Sha256)

        let wrongFingerprint = String(repeating: "0", count: 64)
        #expect(throws: JARVerificationError.fingerprintMismatch(expected: wrongFingerprint, actual: manifest.repoCertSha256)) {
            _ = try JARVerifier.verifyAndExtract(
                jarData: entryJar,
                entryName: "entry.json",
                expectedFingerprintSha256: wrongFingerprint
            )
        }
    }

    @Test("JARVerifier rejects tampered entry.json and tampered .SF signature file")
    func rejectTamperedJarEntries() throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")

        // 1. Repack JAR with modified entry.json (valid ZIP CRC, invalid MANIFEST digest).
        let tamperedEntryJar = try repackZIP(entryJar) { name, bytes in
            if name == "entry.json" {
                var mutated = bytes
                mutated.append(0x20) // trailing space changes SHA-256 while remaining valid JSON
                return mutated
            }
            return bytes
        }
        do {
            _ = try JARVerifier.verifyAndExtract(
                jarData: tamperedEntryJar,
                entryName: "entry.json",
                expectedFingerprintSha256: manifest.repoCertSha256
            )
            Issue.record("Expected entryDigestMismatch")
        } catch let error as JARVerificationError {
            guard case .entryDigestMismatch = error else {
                Issue.record("Expected entryDigestMismatch, got \(error)")
                return
            }
        }

        // 2. Repack JAR with modified META-INF/MANIFEST.MF (valid ZIP CRC, breaks .SF manifest digest).
        let tamperedManifestJar = try repackZIP(entryJar) { name, bytes in
            if name == "META-INF/MANIFEST.MF" {
                var mutated = bytes
                mutated.append(0x0A)
                return mutated
            }
            return bytes
        }
        do {
            _ = try JARVerifier.verifyAndExtract(
                jarData: tamperedManifestJar,
                entryName: "entry.json",
                expectedFingerprintSha256: manifest.repoCertSha256
            )
            Issue.record("Expected manifestDigestMismatch")
        } catch let error as JARVerificationError {
            guard case .manifestDigestMismatch = error else {
                Issue.record("Expected manifestDigestMismatch, got \(error)")
                return
            }
        }

        // 3. Repack JAR with modified META-INF/*.SF (valid ZIP CRC, breaks CMS RSA signature).
        let tamperedSFJar = try repackZIP(entryJar) { name, bytes in
            if name.uppercased().hasSuffix(".SF") {
                var mutated = bytes
                mutated.append(0x0A)
                return mutated
            }
            return bytes
        }
        do {
            _ = try JARVerifier.verifyAndExtract(
                jarData: tamperedSFJar,
                entryName: "entry.json",
                expectedFingerprintSha256: manifest.repoCertSha256
            )
            Issue.record("Expected signatureInvalid")
        } catch let error as JARVerificationError {
            guard case .signatureInvalid = error else {
                Issue.record("Expected signatureInvalid, got \(error)")
                return
            }
        }
    }

    @Test("RFC 7396 JSON Merge Patch merges objects, replaces arrays, and deletes nulls")
    func jsonMergePatchSemantics() throws {
        let target = Data(#"{"a":"b","c":{"d":"e","f":"g"},"arr":[1,2]}"#.utf8)
        let patch = Data(#"{"a":"z","c":{"f":null,"h":42},"arr":[3]}"#.utf8)

        let mergedData = try JSONMergePatch.apply(target: target, patch: patch)
        let obj = try #require(JSONSerialization.jsonObject(with: mergedData) as? [String: Any])
        #expect(obj["a"] as? String == "z")
        let nested = try #require(obj["c"] as? [String: Any])
        #expect(nested["d"] as? String == "e")
        #expect(nested["f"] == nil)
        #expect(nested["h"] as? Int == 42)
        #expect(obj["arr"] as? [Int] == [3])
    }

    @Test("FDroidRepoClient performs full Index v2 sync and verifies SHA-256")
    func fullIndexV2Sync() async throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")
        let indexV2 = try loadFixture("fdroid/index-v2.json")

        let transport = MockHTTPTransport(routes: [
            "/fdroid/repo/entry.jar": HTTPResponse(statusCode: 200, body: entryJar),
            "/fdroid/repo/index-v2.json": HTTPResponse(statusCode: 200, body: indexV2),
        ])
        let client = FDroidRepoClient(transport: transport)
        let repo = FDroidRepoConfig(
            id: "fixture",
            name: "Fixture Repo",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )

        let result = try await client.sync(repo: repo)
        guard case let .updated(index, rawData, usedDiff) = result else {
            Issue.record("Expected .updated result")
            return
        }

        #expect(!usedDiff)
        #expect(rawData == indexV2)
        #expect(index.format == .v2)
        #expect(index.timestamp == manifest.fdroid.currentTimestamp)

        let app = try #require(index.apps[manifest.packageName])
        #expect(app.name == "Fixture App")
        #expect(app.versions.count == 2)
        #expect(app.versions[0].versionCode == 2)
        #expect(app.versions[0].versionName == "1.1.0")
        #expect(app.versions[0].signerSha256s == [manifest.signerASha256])
        #expect(app.versions[0].nativeCode == ["arm64-v8a"])
        #expect(app.versions[0].minSdkVersion == 29)
        #expect(app.versions[1].versionCode == 1)
    }

    @Test("FDroidRepoClient rejects tampered index-v2.json checksum")
    func rejectTamperedIndexV2Checksum() async throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")
        var tamperedIndex = try loadFixture("fdroid/index-v2.json")
        // Flip one character while keeping exact byte length so SHA-256 check catches it.
        if let idx = tamperedIndex.firstIndex(of: UInt8(ascii: "F")) {
            tamperedIndex[idx] = UInt8(ascii: "G")
        }

        let transport = MockHTTPTransport(routes: [
            "/fdroid/repo/entry.jar": HTTPResponse(statusCode: 200, body: entryJar),
            "/fdroid/repo/index-v2.json": HTTPResponse(statusCode: 200, body: tamperedIndex),
        ])
        let client = FDroidRepoClient(transport: transport)
        let repo = FDroidRepoConfig(
            id: "fixture",
            name: "Fixture Repo",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )

        do {
            _ = try await client.sync(repo: repo)
            Issue.record("Expected checksumMismatch error")
        } catch let error as FDroidError {
            if case .checksumMismatch = error {
                // Expected
            } else {
                Issue.record("Unexpected FDroidError: \(error)")
            }
        }
    }

    @Test("FDroidRepoClient applies incremental JSON Merge Patch diff when available")
    func incrementalDiffSync() async throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")
        let fullIndexV2 = try loadFixture("fdroid/index-v2.json")
        let diffPath = "fdroid/diff/\(manifest.fdroid.previousTimestamp).json"
        let diffData = try loadFixture(diffPath)

        // Construct the previous cached index-v2 state (timestamp = previousTimestamp, only v1 present).
        let v2Sha = try #require(manifest.apks["v2"]?.sha256)
        let revertPatch = Data("""
        {
          "repo": { "timestamp": \(manifest.fdroid.previousTimestamp) },
          "packages": {
            "\(manifest.packageName)": {
              "metadata": { "lastUpdated": \(manifest.fdroid.previousTimestamp) },
              "versions": { "\(v2Sha)": null }
            }
          }
        }
        """.utf8)
        let previousRawIndex = try JSONMergePatch.apply(target: fullIndexV2, patch: revertPatch)
        let previousParsed = try FDroidIndexV2Parser.parse(data: previousRawIndex)
        #expect(previousParsed.apps[manifest.packageName]?.versions.count == 1)

        let transport = MockHTTPTransport(routes: [
            "/fdroid/repo/entry.jar": HTTPResponse(statusCode: 200, body: entryJar),
            "/fdroid/repo/diff/\(manifest.fdroid.previousTimestamp).json": HTTPResponse(statusCode: 200, body: diffData),
        ])
        let client = FDroidRepoClient(transport: transport)
        let repo = FDroidRepoConfig(
            id: "fixture",
            name: "Fixture Repo",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )

        let result = try await client.sync(
            repo: repo,
            previousState: FDroidSyncState(
                timestamp: manifest.fdroid.previousTimestamp,
                rawIndexV2Data: previousRawIndex
            )
        )

        guard case let .updated(index, _, usedDiff) = result else {
            Issue.record("Expected .updated via diff")
            return
        }
        #expect(usedDiff)
        #expect(index.timestamp == manifest.fdroid.currentTimestamp)
        #expect(index.apps[manifest.packageName]?.versions.count == 2)
        #expect(index.apps[manifest.packageName]?.versions.first?.versionCode == 2)
        #expect(!transport.requestedPaths.contains("/fdroid/repo/index-v2.json"))
    }

    @Test("FDroidRepoClient enforces timestamp rollback protection and returns notModified when unchanged")
    func rollbackProtectionAndNotModified() async throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")

        let transport = MockHTTPTransport(routes: [
            "/fdroid/repo/entry.jar": HTTPResponse(statusCode: 200, body: entryJar),
        ])
        let client = FDroidRepoClient(transport: transport)
        let repo = FDroidRepoConfig(
            id: "fixture",
            name: "Fixture Repo",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )

        // Same timestamp -> .notModified without requesting index-v2.json
        let unchanged = try await client.sync(
            repo: repo,
            previousState: FDroidSyncState(timestamp: manifest.fdroid.currentTimestamp)
        )
        #expect(unchanged == .notModified(timestamp: manifest.fdroid.currentTimestamp))
        #expect(transport.requestedPaths == ["/fdroid/repo/entry.jar"])

        // Older timestamp than cached -> .timestampRollback
        let newerTimestamp = manifest.fdroid.currentTimestamp + 1_000
        await #expect(throws: FDroidError.timestampRollback(previous: newerTimestamp, received: manifest.fdroid.currentTimestamp)) {
            _ = try await client.sync(
                repo: repo,
                previousState: FDroidSyncState(timestamp: newerTimestamp)
            )
        }
    }

    @Test("FDroidRepoClient falls back to signed index-v1.jar when entry.jar returns 404")
    func indexV1FallbackAndRollback() async throws {
        let manifest = try loadManifest()
        let indexV1Jar = try loadFixture("fdroid/index-v1.jar")

        let transport = MockHTTPTransport(routes: [
            "/fdroid/repo/index-v1.jar": HTTPResponse(statusCode: 200, body: indexV1Jar),
        ])
        let client = FDroidRepoClient(transport: transport)
        let repo = FDroidRepoConfig(
            id: "fixture-v1",
            name: "Fixture Repo v1",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )

        let result = try await client.sync(repo: repo)
        guard case let .updated(index, rawIndexV2, usedDiff) = result else {
            Issue.record("Expected .updated from index-v1 fallback")
            return
        }

        #expect(index.format == .v1)
        #expect(rawIndexV2 == nil)
        #expect(!usedDiff)
        #expect(index.timestamp == manifest.fdroid.currentTimestamp)

        let app = try #require(index.apps[manifest.packageName])
        #expect(app.versions.count == 1)
        #expect(app.versions[0].versionCode == 2)
        #expect(app.versions[0].apkPath == "/sample-app-v2.apk")
        #expect(app.versions[0].signerSha256s == [manifest.signerASha256])

        // Rollback protection also applies to v1 fallback.
        let newerTimestamp = manifest.fdroid.currentTimestamp + 500
        await #expect(throws: FDroidError.timestampRollback(previous: newerTimestamp, received: manifest.fdroid.currentTimestamp)) {
            _ = try await client.sync(
                repo: repo,
                previousState: FDroidSyncState(timestamp: newerTimestamp)
            )
        }
    }

    @Test("FDroidRepoClient handles diff miss fallback, 404 indexNotAvailable, HTTPS enforcement, and v1 MD5 rejection")
    func fdroidEdgeCases() async throws {
        let manifest = try loadManifest()
        let entryJar = try loadFixture("fdroid/entry.jar")
        let indexV2 = try loadFixture("fdroid/index-v2.json")

        // 1. Cached timestamp not present in entry.diffs -> falls back to full index-v2.json.
        let transport = MockHTTPTransport(routes: [
            "/fdroid/repo/entry.jar": HTTPResponse(statusCode: 200, body: entryJar),
            "/fdroid/repo/index-v2.json": HTTPResponse(statusCode: 200, body: indexV2),
        ])
        let client = FDroidRepoClient(transport: transport)
        let repo = FDroidRepoConfig(
            id: "fixture",
            name: "Fixture Repo",
            url: "https://fixtures.teleporter.studio/fdroid/repo",
            fingerprintSha256: manifest.repoCertSha256
        )
        let staleState = FDroidSyncState(timestamp: manifest.fdroid.previousTimestamp - 99_999, rawIndexV2Data: Data("{}".utf8))
        let result = try await client.sync(repo: repo, previousState: staleState)
        guard case let .updated(_, _, usedDiff) = result else {
            Issue.record("Expected full index fallback on diff miss")
            return
        }
        #expect(!usedDiff)
        #expect(transport.requestedPaths.contains("/fdroid/repo/index-v2.json"))

        // 2. Both entry.jar and index-v1.jar return 404 -> indexNotAvailable.
        let emptyClient = FDroidRepoClient(transport: MockHTTPTransport(routes: [:]))
        await #expect(throws: FDroidError.indexNotAvailable) {
            _ = try await emptyClient.sync(repo: repo)
        }

        // 3. Plaintext HTTP rejected for remote hosts (permitted only for localhost/127.0.0.1).
        let insecureRepo = FDroidRepoConfig(
            id: "insecure",
            name: "Insecure",
            url: "http://example.com/repo",
            fingerprintSha256: manifest.repoCertSha256
        )
        await #expect(throws: FDroidError.invalidRepositoryURL("http://example.com/repo")) {
            _ = try await emptyClient.sync(repo: insecureRepo)
        }

        // 4. Index v1 parser skips legacy MD5-only entries.
        let v1WithMD5 = Data("""
        {
          "repo": {"timestamp": 100, "name": "Legacy", "address": "https://example.com/repo"},
          "apps": [{"packageName": "org.example.old", "name": "Old"}],
          "packages": {
            "org.example.old": [
              {"apkName": "old.apk", "hash": "d41d8cd98f00b204e9800998ecf8427e", "hashType": "md5", "versionCode": 1}
            ]
          }
        }
        """.utf8)
        let parsedV1 = try FDroidIndexV1Parser.parse(data: v1WithMD5)
        #expect(parsedV1.apps["org.example.old"]?.versions.isEmpty == true)
    }

    @Test("FDroidIndexV2Parser and FDroidIndexV1Parser extract screenshots and permissions")
    func parseScreenshotsAndPermissions() throws {
        let v2JSON = Data("""
        {
          "repo": {"address": "https://f-droid.org/repo", "timestamp": 100, "name": {"en-US": "F-Droid"}},
          "packages": {
            "org.example.demo": {
              "metadata": {
                "name": {"en-US": "Demo"},
                "screenshots": {
                  "phone": {
                    "en-US": [
                      {"name": "/org.example.demo/en-US/phoneScreenshots/1.png"},
                      {"name": "/org.example.demo/en-US/phoneScreenshots/2.png"}
                    ]
                  }
                }
              },
              "versions": {
                "abc": {
                  "file": {"name": "/demo.apk", "sha256": "\(String(repeating: "a", count: 64))", "size": 100},
                  "manifest": {
                    "versionCode": 1,
                    "versionName": "1.0",
                    "usesPermission": [
                      {"name": "android.permission.INTERNET"},
                      {"name": "android.permission.CAMERA"}
                    ],
                    "usesPermissionSdk23": [
                      {"name": "android.permission.POST_NOTIFICATIONS"},
                      {"name": "android.permission.INTERNET"}
                    ]
                  }
                }
              }
            }
          }
        }
        """.utf8)

        let v2 = try FDroidIndexV2Parser.parse(data: v2JSON)
        let v2App = try #require(v2.apps["org.example.demo"])
        #expect(v2App.screenshots == [
            "/org.example.demo/en-US/phoneScreenshots/1.png",
            "/org.example.demo/en-US/phoneScreenshots/2.png",
        ])
        #expect(v2App.versions[0].permissions == [
            "android.permission.INTERNET",
            "android.permission.CAMERA",
            "android.permission.POST_NOTIFICATIONS",
        ])

        let v1JSON = Data("""
        {
          "repo": {"timestamp": 100, "name": "F-Droid", "address": "https://f-droid.org/repo"},
          "apps": [
            {
              "packageName": "org.example.v1",
              "name": "V1 App",
              "localized": {
                "en-US": {"phoneScreenshots": ["screen1.png"]}
              }
            }
          ],
          "packages": {
            "org.example.v1": [
              {
                "apkName": "v1.apk",
                "hash": "\(String(repeating: "b", count: 64))",
                "hashType": "sha256",
                "versionCode": 5,
                "versionName": "5.0",
                "uses-permission": [["android.permission.INTERNET", null]],
                "uses-permission-sdk-23": [["android.permission.POST_NOTIFICATIONS", null]]
              }
            ]
          }
        }
        """.utf8)

        let v1 = try FDroidIndexV1Parser.parse(data: v1JSON)
        let v1App = try #require(v1.apps["org.example.v1"])
        #expect(v1App.screenshots == ["/org.example.v1/en-US/phoneScreenshots/screen1.png"])
        #expect(v1App.versions[0].permissions == [
            "android.permission.INTERNET",
            "android.permission.POST_NOTIFICATIONS",
        ])
    }

    @Test("ZIPArchive rejects duplicate entry names and corrupted CRC-32")
    func zipSecurityGuards() throws {
        let entryJar = try loadFixture("fdroid/entry.jar")

        // Corrupt a byte in compressed/stored data without updating CRC -> crcMismatch.
        let storedJar = try repackZIP(entryJar) { _, bytes in bytes }
        let archive = try ZIPArchive(data: storedJar)
        let target = try #require(archive.entry(named: "entry.json"))
        var corruptedCRC = storedJar
        let dataStart = target.localHeaderOffset + 30 + "entry.json".utf8.count
        corruptedCRC[dataStart] ^= 0xFF
        let corruptedArchive = try ZIPArchive(data: corruptedCRC)
        do {
            _ = try corruptedArchive.extractData(named: "entry.json")
            Issue.record("Expected crcMismatch")
        } catch let error as ZIPArchiveError {
            guard case .crcMismatch = error else {
                Issue.record("Expected crcMismatch, got \(error)")
                return
            }
        }

        // Duplicate entry name in central directory -> duplicateEntry.
        let duplicateZIP = makeDuplicateNameZIP(name: "entry.json")
        #expect(throws: ZIPArchiveError.duplicateEntry("entry.json")) {
            _ = try ZIPArchive(data: duplicateZIP)
        }
    }

    @Test("FDroidVersionSelector picks highest compatible ABI/SDK version and excludes 32-bit-only builds on 64-bit-only phones")
    func fdroidVersionSelectorCompatibility() {
        let signerA = String(repeating: "A", count: 64)
        let signerB = String(repeating: "B", count: 64)

        let vArm32 = FDroidPackageVersion(
            packageName: "org.example.app", versionCode: 10, versionName: "2.0",
            apkPath: "/v10-arm32.apk", sha256: "1", size: 100,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerA], nativeCode: ["armeabi-v7a"], added: nil, whatsNew: nil
        )
        let vArm64 = FDroidPackageVersion(
            packageName: "org.example.app", versionCode: 10, versionName: "2.0",
            apkPath: "/v10-arm64.apk", sha256: "2", size: 100,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerA], nativeCode: ["arm64-v8a"], added: nil, whatsNew: nil
        )
        let vUniversalWrongSigner = FDroidPackageVersion(
            packageName: "org.example.app", versionCode: 11, versionName: "2.1",
            apkPath: "/v11-uni.apk", sha256: "3", size: 100,
            minSdkVersion: 29, targetSdkVersion: 36, maxSdkVersion: nil,
            signerSha256s: [signerB], nativeCode: [], added: nil, whatsNew: nil
        )
        let vTooNewSDK = FDroidPackageVersion(
            packageName: "org.example.app", versionCode: 12, versionName: "3.0",
            apkPath: "/v12.apk", sha256: "4", size: 100,
            minSdkVersion: 39, targetSdkVersion: 39, maxSdkVersion: nil,
            signerSha256s: [signerA], nativeCode: ["arm64-v8a"], added: nil, whatsNew: nil
        )

        let pixel = AndroidDeviceProperties(
            manufacturer: "Google", model: "Pixel 11 Pro XL", device: "kodiak",
            androidRelease: "17", sdkInt: 37,
            supportedABIs: ["arm64-v8a"], supported32BitABIs: []
        )
        let installed = InstalledPackageInfo(
            packageName: "org.example.app", versionCode: 9, versionName: "1.9",
            signerSha256s: [signerA]
        )

        #expect(!FDroidVersionSelector.evaluate(vArm32, for: pixel).isCompatible)
        #expect(!FDroidVersionSelector.evaluate(vTooNewSDK, for: pixel).isCompatible)
        #expect(FDroidVersionSelector.evaluate(vArm64, for: pixel) == .compatible(abiRank: 0))

        // Without installed signer constraint: picks v11 universal (highest compatible versionCode).
        let bestAny = FDroidVersionSelector.bestCompatible(from: [vArm32, vArm64, vUniversalWrongSigner, vTooNewSDK], for: pixel)
        #expect(bestAny?.sha256 == "3")

        // With installed signer A constraint: skips v11 (signer B), skips v12 (SDK 39), skips v10 arm32, picks v10 arm64!
        let bestMatched = FDroidVersionSelector.bestCompatible(
            from: [vArm32, vArm64, vUniversalWrongSigner, vTooNewSDK],
            for: pixel,
            matchingInstalled: installed
        )
        #expect(bestMatched?.sha256 == "2")
    }

    private func makeDuplicateNameZIP(name: String) -> Data {
        let nameBytes = Data(name.utf8)
        let content = Data("hi".utf8)
        let crc: UInt32 = content.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, ptr, uInt(content.count)))
        }
        var out = Data()
        var cd = Data()
        for _ in 0..<2 {
            let offset = UInt32(out.count)
            appendUInt32(&out, 0x0403_4b50)
            appendUInt16(&out, 20); appendUInt16(&out, 0); appendUInt16(&out, 0); appendUInt16(&out, 0); appendUInt16(&out, 0)
            appendUInt32(&out, crc); appendUInt32(&out, UInt32(content.count)); appendUInt32(&out, UInt32(content.count))
            appendUInt16(&out, UInt16(nameBytes.count)); appendUInt16(&out, 0)
            out.append(nameBytes); out.append(content)

            appendUInt32(&cd, 0x0201_4b50)
            appendUInt16(&cd, 20); appendUInt16(&cd, 20); appendUInt16(&cd, 0); appendUInt16(&cd, 0); appendUInt16(&cd, 0); appendUInt16(&cd, 0)
            appendUInt32(&cd, crc); appendUInt32(&cd, UInt32(content.count)); appendUInt32(&cd, UInt32(content.count))
            appendUInt16(&cd, UInt16(nameBytes.count)); appendUInt16(&cd, 0); appendUInt16(&cd, 0); appendUInt16(&cd, 0); appendUInt16(&cd, 0)
            appendUInt32(&cd, 0); appendUInt32(&cd, offset)
            cd.append(nameBytes)
        }
        let cdOffset = UInt32(out.count)
        out.append(cd)
        appendUInt32(&out, 0x0605_4b50)
        appendUInt16(&out, 0); appendUInt16(&out, 0); appendUInt16(&out, 2); appendUInt16(&out, 2)
        appendUInt32(&out, UInt32(cd.count)); appendUInt32(&out, cdOffset); appendUInt16(&out, 0)
        return out
    }

    /// Rebuilds a minimal stored (method 0) ZIP archive from an existing archive while mutating selected entry bytes,
    /// keeping valid ZIP CRCs so tests exercise JAR cryptographic verification rather than ZIP corruption.
    private func repackZIP(_ zipData: Data, transform: (String, Data) -> Data) throws -> Data {
        let archive = try ZIPArchive(data: zipData)
        var out = Data()
        var centralDirectory = Data()

        for entry in archive.entries {
            let content = transform(entry.name, try archive.extractData(for: entry))
            let nameBytes = Data(entry.name.utf8)
            let crc: UInt32 = content.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(zlib.crc32(0, ptr, uInt(content.count)))
            }
            let localOffset = UInt32(out.count)

            // Local file header
            appendUInt32(&out, 0x0403_4b50)
            appendUInt16(&out, 20) // version needed
            appendUInt16(&out, 0)  // flags
            appendUInt16(&out, 0)  // stored
            appendUInt16(&out, 0)  // mod time
            appendUInt16(&out, 0)  // mod date
            appendUInt32(&out, crc)
            appendUInt32(&out, UInt32(content.count))
            appendUInt32(&out, UInt32(content.count))
            appendUInt16(&out, UInt16(nameBytes.count))
            appendUInt16(&out, 0)  // extra len
            out.append(nameBytes)
            out.append(content)

            // Central directory header
            appendUInt32(&centralDirectory, 0x0201_4b50)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, UInt32(content.count))
            appendUInt32(&centralDirectory, UInt32(content.count))
            appendUInt16(&centralDirectory, UInt16(nameBytes.count))
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, 0)
            appendUInt32(&centralDirectory, localOffset)
            centralDirectory.append(nameBytes)
        }

        let cdOffset = UInt32(out.count)
        out.append(centralDirectory)

        // End of central directory
        appendUInt32(&out, 0x0605_4b50)
        appendUInt16(&out, 0)
        appendUInt16(&out, 0)
        appendUInt16(&out, UInt16(archive.entries.count))
        appendUInt16(&out, UInt16(archive.entries.count))
        appendUInt32(&out, UInt32(centralDirectory.count))
        appendUInt32(&out, cdOffset)
        appendUInt16(&out, 0)

        return out
    }

    private func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}
