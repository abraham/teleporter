import Foundation
import Testing
@testable import TeleporterCore

private struct APKFixtureManifest: Decodable {
    struct Entry: Decodable {
        let file: String
        let versionCode: Int64
        let versionName: String
        let sha256: String
        let size: Int64
        let signerSha256: String
    }

    let packageName: String
    let signerASha256: String
    let signerBSha256: String
    let apks: [String: Entry]
}

@Suite("Local Pure-Swift APK Inspector")
struct APKInspectorTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    private func loadManifest() throws -> APKFixtureManifest {
        let data = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("fixtures-manifest.json"))
        return try JSONDecoder().decode(APKFixtureManifest.self, from: data)
    }

    @Test("APKInspector extracts manifest metadata and verifies v3/v2 signing cert SHA-256 on real APKs")
    func inspectSignedFixtureAPKs() throws {
        let manifest = try loadManifest()

        let v1Meta = try #require(manifest.apks["v1"])
        let v1Result = try APKInspector.inspect(url: Self.fixturesDir.appendingPathComponent(v1Meta.file))
        #expect(v1Result.manifest.packageName == manifest.packageName)
        #expect(v1Result.manifest.versionCode == 1)
        #expect(v1Result.manifest.versionName == "1.0.0")
        #expect(v1Result.manifest.minSdkVersion == 29)
        #expect(v1Result.manifest.targetSdkVersion == 36)
        #expect(v1Result.fileSha256 == v1Meta.sha256)
        #expect(v1Result.fileSize == v1Meta.size)
        #expect(v1Result.signingSchemeVersion == 3)
        #expect(v1Result.primarySignerSha256 == manifest.signerASha256)
        #expect(v1Result.matchesSigner(manifest.signerASha256))
        #expect(!v1Result.matchesSigner(manifest.signerBSha256))

        let v2Meta = try #require(manifest.apks["v2"])
        let v2Result = try APKInspector.inspect(url: Self.fixturesDir.appendingPathComponent(v2Meta.file))
        #expect(v2Result.manifest.versionCode == 2)
        #expect(v2Result.manifest.versionName == "1.1.0")
        #expect(v2Result.primarySignerSha256 == manifest.signerASha256)
        #expect(v2Result.matchesSigner(v1Result.primarySignerSha256!))

        let v3Meta = try #require(manifest.apks["v3WrongSigner"])
        let v3Result = try APKInspector.inspect(url: Self.fixturesDir.appendingPathComponent(v3Meta.file))
        #expect(v3Result.manifest.versionCode == 3)
        #expect(v3Result.manifest.versionName == "2.0.0")
        #expect(v3Result.primarySignerSha256 == manifest.signerBSha256)
        #expect(!v3Result.matchesSigner(manifest.signerASha256))
        #expect(v3Result.matchesSigner(manifest.signerBSha256))
    }

    @Test("APKInspector rejects tampered APK content (digest mismatch) and missing signing block")
    func rejectTamperedAndUnsignedAPKs() throws {
        let manifest = try loadManifest()
        let v1Meta = try #require(manifest.apks["v1"])
        let apkData = try Data(contentsOf: Self.fixturesDir.appendingPathComponent(v1Meta.file))

        // 1. Append a ZIP comment to EOCD (valid ZIP, changes EOCD bytes covered by v2/v3 whole-APK digest).
        var tamperedEOCD = apkData
        let archive = try ZIPArchive(data: apkData)
        let commentLenOffset = archive.endOfCentralDirectoryOffset + 20
        tamperedEOCD[commentLenOffset] = 1
        tamperedEOCD[commentLenOffset + 1] = 0
        tamperedEOCD.append(UInt8(ascii: "X"))

        do {
            _ = try APKInspector.inspect(data: tamperedEOCD)
            Issue.record("Expected digestMismatch on modified EOCD")
        } catch let error as APKInspectionError {
            guard case .signatureError(.digestMismatch) = error else {
                Issue.record("Expected .signatureError(.digestMismatch), got \(error)")
                return
            }
        }

        // 2. Corrupt the signing block magic ("APK Sig Block 42") -> missingSigningBlock.
        var strippedMagic = apkData
        strippedMagic[archive.centralDirectoryOffset - 1] ^= 0xFF
        do {
            _ = try APKInspector.inspect(data: strippedMagic)
            Issue.record("Expected missingSigningBlock when magic is corrupted")
        } catch let error as APKInspectionError {
            #expect(error == .signatureError(.missingSigningBlock))
        }
    }
}
