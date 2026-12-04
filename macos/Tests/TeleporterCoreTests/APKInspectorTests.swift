import CryptoKit
import Foundation
import Security
import Testing
import zlib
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

        // 2. Corrupt the signing block magic ("APK Sig Block 42") -> APKSigningBlockVerifier sees missingSigningBlock,
        // and APKInspector cleanly falls back to v1 JAR signature verification (since fixture APKs are v1+v2+v3 signed).
        var strippedMagic = apkData
        strippedMagic[archive.centralDirectoryOffset - 1] ^= 0xFF
        let v1FallbackResult = try APKInspector.inspect(data: strippedMagic)
        #expect(v1FallbackResult.signingSchemeVersion == 1)
        #expect(v1FallbackResult.primarySignerSha256 == manifest.signerASha256)

        // 3. Corrupt a byte inside the v3 block's signature bytes -> signatureVerificationFailed.
        // Locate the v3 block ID (0xf05368c0 LE = c0 68 53 f0) inside the signing block and flip the last byte before
        // the next pair/footer (inside the signature or publicKey section).
        let v3IDBytes = Data([0xC0, 0x68, 0x53, 0xF0])
        let v3Range = try #require(apkData.range(of: v3IDBytes))
        // Walk to signatures sequence inside v3 signer and flip a signature byte.
        var tamperedV3Sig = apkData
        let v3PairLenOffset = v3Range.lowerBound - 8
        let v3ValueStart = v3Range.upperBound
        let v3PairLen = Int(
            UInt64(apkData[v3PairLenOffset])
                | (UInt64(apkData[v3PairLenOffset + 1]) << 8)
                | (UInt64(apkData[v3PairLenOffset + 2]) << 16)
                | (UInt64(apkData[v3PairLenOffset + 3]) << 24)
        )
        // Flip a byte near the middle of the v3 signature (after signedData + min/maxSDK, before SPKI).
        // Parse lengths cleanly so we hit the actual RSA signature bytes.
        func u32(_ d: Data, _ o: Int) -> Int {
            Int(UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24))
        }
        let signerStart = v3ValueStart + 8 // skip signers len + signer[0] len
        let signedDataLen = u32(apkData, signerStart)
        let sigsOffset = signerStart + 4 + signedDataLen + 8 // skip minSDK + maxSDK
        let sigEntryStart = sigsOffset + 4 + 4 + 4 + 4 // sigs len + entry len + algID + sigBytes len
        #expect(sigEntryStart < v3ValueStart + v3PairLen - 4)
        tamperedV3Sig[sigEntryStart] ^= 0xFF

        do {
            _ = try APKInspector.inspect(data: tamperedV3Sig)
            Issue.record("Expected signatureVerificationFailed on corrupted v3 signature")
        } catch let error as APKInspectionError {
            guard case .signatureError(.signatureVerificationFailed) = error else {
                Issue.record("Expected .signatureError(.signatureVerificationFailed), got \(error)")
                return
            }
        }

        // 4. Mask out v3 block ID so APKSigningBlockVerifier exercises APK Signature Scheme v2 (0x7109871a).
        var v2OnlyAPK = apkData
        v2OnlyAPK[v3Range.lowerBound] = 0xAA
        let v2Result = try APKInspector.inspect(data: v2OnlyAPK)
        #expect(v2Result.signingSchemeVersion == 2)
        #expect(v2Result.primarySignerSha256 == manifest.signerASha256)

        // 5. Truly unsigned ZIP (no signing block and no META-INF/*.SF) -> v1SignatureError(.missingSignatureFiles).
        let manifestBytes = try archive.extractData(named: "AndroidManifest.xml")
        let unsignedZIP = makeMinimalStoredZIP(entries: [
            ("AndroidManifest.xml", manifestBytes),
            ("lib/arm64-v8a/libfoo.so", Data([0x7F, 0x45, 0x4C, 0x46])),
        ])
        do {
            _ = try APKInspector.inspect(data: unsignedZIP)
            Issue.record("Expected v1SignatureError(.missingManifest) for unsigned ZIP")
        } catch let error as APKInspectionError {
            #expect(error == .v1SignatureError(.missingManifest))
        }
    }

    @Test("BinaryXMLParser handles UTF-16LE string pool, 64-bit versionCodeMajor, maxSdkVersion, and resource-ID-only attrs")
    func parseSyntheticUTF16AXMLWithVersionCodeMajor() throws {
        let axml = buildSyntheticUTF16Manifest(
            packageName: "studio.teleporter.utf16test",
            versionCode: 42,
            versionCodeMajor: 3,
            versionName: "9.8.7",
            minSdk: 29,
            targetSdk: 37,
            maxSdk: 38
        )
        let info = try BinaryXMLParser.parseManifest(from: axml)
        #expect(info.packageName == "studio.teleporter.utf16test")
        #expect(info.versionCode == ((Int64(3) << 32) | 42))
        #expect(info.versionName == "9.8.7")
        #expect(info.minSdkVersion == 29)
        #expect(info.targetSdkVersion == 37)
        #expect(info.maxSdkVersion == 38)
    }

    private func makeMinimalStoredZIP(entries: [(String, Data)]) -> Data {
        var out = Data()
        var cd = Data()
        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let offset = UInt32(out.count)
            let crc = crc32Value(content)
            appendU32(&out, 0x0403_4b50)
            appendU16(&out, 20); appendU16(&out, 0); appendU16(&out, 0); appendU16(&out, 0); appendU16(&out, 0)
            appendU32(&out, crc); appendU32(&out, UInt32(content.count)); appendU32(&out, UInt32(content.count))
            appendU16(&out, UInt16(nameData.count)); appendU16(&out, 0)
            out.append(nameData); out.append(content)

            appendU32(&cd, 0x0201_4b50)
            appendU16(&cd, 20); appendU16(&cd, 20); appendU16(&cd, 0); appendU16(&cd, 0); appendU16(&cd, 0); appendU16(&cd, 0)
            appendU32(&cd, crc); appendU32(&cd, UInt32(content.count)); appendU32(&cd, UInt32(content.count))
            appendU16(&cd, UInt16(nameData.count)); appendU16(&cd, 0); appendU16(&cd, 0); appendU16(&cd, 0); appendU16(&cd, 0)
            appendU32(&cd, 0); appendU32(&cd, offset)
            cd.append(nameData)
        }
        let cdOffset = UInt32(out.count)
        out.append(cd)
        appendU32(&out, 0x0605_4b50)
        appendU16(&out, 0); appendU16(&out, 0)
        appendU16(&out, UInt16(entries.count)); appendU16(&out, UInt16(entries.count))
        appendU32(&out, UInt32(cd.count)); appendU32(&out, cdOffset); appendU16(&out, 0)
        return out
    }

    private func buildSyntheticUTF16Manifest(
        packageName: String,
        versionCode: Int32,
        versionCodeMajor: Int32,
        versionName: String,
        minSdk: Int32,
        targetSdk: Int32,
        maxSdk: Int32
    ) -> Data {
        // Indices 0..5 have empty attribute names to verify resource-ID-only resolution.
        let strings = [
            "", "", "", "", "", "",       // 0..5 -> resource IDs for versionCode, versionCodeMajor, versionName, minSdk, targetSdk, maxSdk
            "manifest",                   // 6
            "uses-sdk",                   // 7
            "package",                    // 8
            packageName,                  // 9
            versionName,                  // 10
        ]
        let resIDs: [UInt32] = [
            0x0101_021B, // versionCode
            0x0101_0576, // versionCodeMajor
            0x0101_021C, // versionName
            0x0101_020C, // minSdkVersion
            0x0101_0270, // targetSdkVersion
            0x0101_0271, // maxSdkVersion
        ]

        // 1. UTF-16LE StringPool chunk
        var stringOffsets = Data()
        var stringBytes = Data()
        for s in strings {
            appendU32(&stringOffsets, UInt32(stringBytes.count))
            let utf16 = Array(s.utf16)
            appendU16(&stringBytes, UInt16(utf16.count))
            for unit in utf16 { appendU16(&stringBytes, unit) }
            appendU16(&stringBytes, 0) // null terminator
        }
        while stringBytes.count % 4 != 0 { stringBytes.append(0) }
        let spHeaderSize: UInt16 = 28
        let spStringsStart = UInt32(Int(spHeaderSize) + stringOffsets.count)
        let spChunkSize = spStringsStart + UInt32(stringBytes.count)
        var spChunk = Data()
        appendU16(&spChunk, 0x0001); appendU16(&spChunk, spHeaderSize); appendU32(&spChunk, spChunkSize)
        appendU32(&spChunk, UInt32(strings.count))
        appendU32(&spChunk, 0) // styleCount
        appendU32(&spChunk, 0) // flags = 0 (UTF-16LE)
        appendU32(&spChunk, spStringsStart)
        appendU32(&spChunk, 0) // stylesStart
        spChunk.append(stringOffsets)
        spChunk.append(stringBytes)

        // 2. ResourceMap chunk
        var resChunk = Data()
        appendU16(&resChunk, 0x0180); appendU16(&resChunk, 8); appendU32(&resChunk, UInt32(8 + resIDs.count * 4))
        for id in resIDs { appendU32(&resChunk, id) }

        func makeStartElement(nameIdx: Int32, attrs: [(nameIdx: Int32, rawValIdx: Int32, type: UInt8, data: Int32)]) -> Data {
            var c = Data()
            let chunkSize = UInt32(16 + 20 + attrs.count * 20)
            appendU16(&c, 0x0102); appendU16(&c, 16); appendU32(&c, chunkSize)
            appendU32(&c, 1); appendU32(&c, 0xFFFF_FFFF) // lineNumber, comment
            appendU32(&c, 0xFFFF_FFFF); appendU32(&c, UInt32(bitPattern: nameIdx))
            appendU16(&c, 20); appendU16(&c, 20); appendU16(&c, UInt16(attrs.count))
            appendU16(&c, 0); appendU16(&c, 0); appendU16(&c, 0)
            for a in attrs {
                appendU32(&c, 0xFFFF_FFFF)
                appendU32(&c, UInt32(bitPattern: a.nameIdx))
                appendU32(&c, UInt32(bitPattern: a.rawValIdx))
                appendU16(&c, 8); c.append(0); c.append(a.type)
                appendU32(&c, UInt32(bitPattern: a.data))
            }
            return c
        }

        let manifestElem = makeStartElement(nameIdx: 6, attrs: [
            (8, 9, 0x03, 9),
            (0, -1, 0x10, versionCode),
            (1, -1, 0x10, versionCodeMajor),
            (2, 10, 0x03, 10),
        ])
        let usesSdkElem = makeStartElement(nameIdx: 7, attrs: [
            (3, -1, 0x10, minSdk),
            (4, -1, 0x10, targetSdk),
            (5, -1, 0x10, maxSdk),
        ])

        let totalSize = UInt32(8 + spChunk.count + resChunk.count + manifestElem.count + usesSdkElem.count)
        var out = Data()
        appendU16(&out, 0x0003); appendU16(&out, 8); appendU32(&out, totalSize)
        out.append(spChunk); out.append(resChunk); out.append(manifestElem); out.append(usesSdkElem)
        return out
    }

    private func crc32Value(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    @Test("APKSigningBlockVerifier cryptographically verifies v3 proof-of-rotation lineage and rejects forgeries")
    func verifyV3ProofOfRotationChainAndRejectForgeries() throws {
        let (keyA, certA) = try generateSelfSignedECP256Identity(commonName: "Signer A", serial: 1)
        let (keyB, certB) = try generateSelfSignedECP256Identity(commonName: "Signer B", serial: 2)
        let (keyC, certC) = try generateSelfSignedECP256Identity(commonName: "Signer C", serial: 3)
        let fpA = SHA256.hash(data: certA).map { String(format: "%02X", $0) }.joined()

        let ecdsaSha256AlgID: UInt32 = 0x0201
        let ecdsaSha512AlgID: UInt32 = 0x0202

        // 1. Valid 2-level rotation: Cert A signs rotation to Cert B (APK leaf signer).
        let validAttrs = try buildProofOfRotationAttribute(levels: [
            (certDER: certA, signedAlgID: 0, flags: 31, nextAlgID: ecdsaSha256AlgID, signerKey: nil),
            (certDER: certB, signedAlgID: ecdsaSha256AlgID, flags: 31, nextAlgID: 0, signerKey: keyA),
        ])
        let pastSigners = try APKSigningBlockVerifier.verifyV3ProofOfRotation(
            from: validAttrs,
            currentLeafCertDER: certB
        )
        #expect(pastSigners == [fpA])

        // 2. Forged lineage: attacker claims Cert A rotated to Cert B, but signs level 2 with attacker's key B.
        let forgedAttrs = try buildProofOfRotationAttribute(levels: [
            (certDER: certA, signedAlgID: 0, flags: 31, nextAlgID: ecdsaSha256AlgID, signerKey: nil),
            (certDER: certB, signedAlgID: ecdsaSha256AlgID, flags: 31, nextAlgID: 0, signerKey: keyB),
        ])
        do {
            _ = try APKSigningBlockVerifier.verifyV3ProofOfRotation(from: forgedAttrs, currentLeafCertDER: certB)
            Issue.record("Expected invalidProofOfRotation for forged rotation signature")
        } catch let error as APKSignatureError {
            guard case .invalidProofOfRotation = error else {
                Issue.record("Expected .invalidProofOfRotation, got \(error)")
                return
            }
        }

        // 3. Algorithm ID mismatch between level 1 nextAlgID and level 2 signedAlgID.
        let algMismatchAttrs = try buildProofOfRotationAttribute(levels: [
            (certDER: certA, signedAlgID: 0, flags: 31, nextAlgID: ecdsaSha256AlgID, signerKey: nil),
            (certDER: certB, signedAlgID: ecdsaSha512AlgID, flags: 31, nextAlgID: 0, signerKey: keyA),
        ])
        do {
            _ = try APKSigningBlockVerifier.verifyV3ProofOfRotation(from: algMismatchAttrs, currentLeafCertDER: certB)
            Issue.record("Expected invalidProofOfRotation for algorithm ID mismatch")
        } catch let error as APKSignatureError {
            guard case .invalidProofOfRotation = error else {
                Issue.record("Expected .invalidProofOfRotation, got \(error)")
                return
            }
        }

        // 4. Terminal cert in lineage does not match APK leaf signer (Cert C instead of Cert B).
        do {
            _ = try APKSigningBlockVerifier.verifyV3ProofOfRotation(from: validAttrs, currentLeafCertDER: certC)
            Issue.record("Expected invalidProofOfRotation when terminal cert != APK leaf cert")
        } catch let error as APKSignatureError {
            guard case .invalidProofOfRotation = error else {
                Issue.record("Expected .invalidProofOfRotation, got \(error)")
                return
            }
        }

        // 5. Duplicate certificate in lineage is rejected.
        let duplicateCertAttrs = try buildProofOfRotationAttribute(levels: [
            (certDER: certA, signedAlgID: 0, flags: 31, nextAlgID: ecdsaSha256AlgID, signerKey: nil),
            (certDER: certA, signedAlgID: ecdsaSha256AlgID, flags: 31, nextAlgID: 0, signerKey: keyA),
        ])
        do {
            _ = try APKSigningBlockVerifier.verifyV3ProofOfRotation(from: duplicateCertAttrs, currentLeafCertDER: certA)
            Issue.record("Expected invalidProofOfRotation for duplicate certificate")
        } catch let error as APKSignatureError {
            guard case .invalidProofOfRotation = error else {
                Issue.record("Expected .invalidProofOfRotation, got \(error)")
                return
            }
        }

        // 6. Duplicate proof-of-rotation attributes are rejected.
        var duplicatedAttrs = validAttrs
        duplicatedAttrs.append(validAttrs)
        do {
            _ = try APKSigningBlockVerifier.verifyV3ProofOfRotation(from: duplicatedAttrs, currentLeafCertDER: certB)
            Issue.record("Expected invalidProofOfRotation for duplicate proof-of-rotation attribute")
        } catch let error as APKSignatureError {
            guard case .invalidProofOfRotation = error else {
                Issue.record("Expected .invalidProofOfRotation, got \(error)")
                return
            }
        }
        _ = keyC // suppress unused binding
    }

    @Test("ZIPArchive enforces maxUncompressedSize on declared headers and mid-stream deflate bombs")
    func zipArchiveEnforcesMaxUncompressedSizeAndBlocksDeflateBombs() throws {
        // 1. Declared header size exceeding maxUncompressedSize is rejected immediately before allocation.
        let smallPayload = Data(repeating: 0x41, count: 1024)
        let storedZIP = makeMinimalStoredZIP(entries: [("payload.bin", smallPayload)])
        let storedArchive = try ZIPArchive(data: storedZIP)
        #expect(throws: ZIPArchiveError.entryTooLarge(name: "payload.bin", size: 1024, maxAllowed: 512)) {
            _ = try storedArchive.extractData(named: "payload.bin", maxUncompressedSize: 512)
        }

        // 2. Deflate bomb: header lies (claims 16 bytes), while compressed stream actually inflates to 256 KiB.
        let hugeZeros = Data(repeating: 0, count: 256 * 1024)
        let deflatedZeros = try rawDeflate(hugeZeros)
        #expect(deflatedZeros.count < 4096)

        let bombZIP = makeDeflatedZIPWithCustomHeaderSize(
            name: "bomb.bin",
            compressed: deflatedZeros,
            declaredUncompressedSize: 16,
            crc32: crc32Value(hugeZeros)
        )
        let bombArchive = try ZIPArchive(data: bombZIP)
        do {
            _ = try bombArchive.extractData(named: "bomb.bin", maxUncompressedSize: 32 * 1024)
            Issue.record("Expected entryTooLarge for deflate bomb")
        } catch let error as ZIPArchiveError {
            guard case let .entryTooLarge(name, _, maxAllowed) = error else {
                Issue.record("Expected .entryTooLarge, got \(error)")
                return
            }
            #expect(name == "bomb.bin")
            #expect(maxAllowed == 32 * 1024)
        }
    }

    private func rawDeflate(_ input: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_BEST_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        #expect(initStatus == Z_OK)
        defer { deflateEnd(&stream) }

        let outputCapacity = input.count + 1024
        var output = Data(count: outputCapacity)
        let produced: Int = input.withUnsafeBytes { rawIn in
            output.withUnsafeMutableBytes { rawOut in
                stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress!)
                stream.avail_in = uInt(input.count)
                stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress!
                stream.avail_out = uInt(outputCapacity)
                let status = deflate(&stream, Z_FINISH)
                #expect(status == Z_STREAM_END)
                return Int(stream.total_out)
            }
        }
        output.count = produced
        return output
    }

    private func makeDeflatedZIPWithCustomHeaderSize(
        name: String,
        compressed: Data,
        declaredUncompressedSize: UInt32,
        crc32: UInt32
    ) -> Data {
        let nameData = Data(name.utf8)
        var out = Data()
        appendU32(&out, 0x0403_4b50)
        appendU16(&out, 20); appendU16(&out, 0); appendU16(&out, 8); appendU16(&out, 0); appendU16(&out, 0)
        appendU32(&out, crc32); appendU32(&out, UInt32(compressed.count)); appendU32(&out, declaredUncompressedSize)
        appendU16(&out, UInt16(nameData.count)); appendU16(&out, 0)
        out.append(nameData); out.append(compressed)

        let cdOffset = UInt32(out.count)
        var cd = Data()
        appendU32(&cd, 0x0201_4b50)
        appendU16(&cd, 20); appendU16(&cd, 20); appendU16(&cd, 0); appendU16(&cd, 8); appendU16(&cd, 0); appendU16(&cd, 0)
        appendU32(&cd, crc32); appendU32(&cd, UInt32(compressed.count)); appendU32(&cd, declaredUncompressedSize)
        appendU16(&cd, UInt16(nameData.count)); appendU16(&cd, 0); appendU16(&cd, 0); appendU16(&cd, 0); appendU16(&cd, 0)
        appendU32(&cd, 0); appendU32(&cd, 0)
        cd.append(nameData)

        out.append(cd)
        appendU32(&out, 0x0605_4b50)
        appendU16(&out, 0); appendU16(&out, 0)
        appendU16(&out, 1); appendU16(&out, 1)
        appendU32(&out, UInt32(cd.count)); appendU32(&out, cdOffset); appendU16(&out, 0)
        return out
    }

    private func buildProofOfRotationAttribute(
        levels: [(certDER: Data, signedAlgID: UInt32, flags: UInt32, nextAlgID: UInt32, signerKey: SecKey?)]
    ) throws -> Data {
        var porBody = Data()
        appendU32(&porBody, 1) // version = 1

        for level in levels {
            var signedNode = Data()
            appendLengthPrefixed(&signedNode, level.certDER)
            appendU32(&signedNode, level.signedAlgID)

            let signature: Data
            if let signerKey = level.signerKey {
                var cfError: Unmanaged<CFError>?
                guard let sig = SecKeyCreateSignature(
                    signerKey,
                    .ecdsaSignatureMessageX962SHA256,
                    signedNode as CFData,
                    &cfError
                ) as Data? else {
                    throw cfError!.takeRetainedValue() as Error
                }
                signature = sig
            } else {
                signature = Data()
            }

            var levelBytes = Data()
            appendLengthPrefixed(&levelBytes, signedNode)
            appendU32(&levelBytes, level.flags)
            appendU32(&levelBytes, level.nextAlgID)
            appendLengthPrefixed(&levelBytes, signature)
            appendLengthPrefixed(&porBody, levelBytes)
        }

        var attr = Data()
        appendU32(&attr, 0x3BA0_6F8C)
        attr.append(porBody)

        var attrsSeq = Data()
        appendLengthPrefixed(&attrsSeq, attr)
        return attrsSeq
    }

    private func generateSelfSignedECP256Identity(commonName: String, serial: UInt8) throws -> (SecKey, Data) {
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, &cfError),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let rawPubKey = SecKeyCopyExternalRepresentation(publicKey, &cfError) as Data? else {
            throw cfError!.takeRetainedValue() as Error
        }

        func derLength(_ count: Int) -> Data {
            if count < 0x80 { return Data([UInt8(count)]) }
            if count < 0x100 { return Data([0x81, UInt8(count)]) }
            return Data([0x82, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)])
        }
        func derTLV(_ tag: UInt8, _ value: Data) -> Data {
            var d = Data([tag])
            d.append(derLength(value.count))
            d.append(value)
            return d
        }

        let ecdsaSha256Alg = Data([0x30, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
        let ecPubKeyAlg = Data([
            0x30, 0x13,
            0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
        ])
        var pubBitString = Data([0x00])
        pubBitString.append(rawPubKey)
        var spkiBody = Data()
        spkiBody.append(ecPubKeyAlg)
        spkiBody.append(derTLV(0x03, pubBitString))
        let spki = derTLV(0x30, spkiBody)

        let cnOID = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        var rdnBody = Data()
        rdnBody.append(cnOID)
        rdnBody.append(derTLV(0x0C, Data(commonName.utf8)))
        let name = derTLV(0x30, derTLV(0x31, derTLV(0x30, rdnBody)))

        var validityBody = Data()
        validityBody.append(derTLV(0x17, Data("250101000000Z".utf8)))
        validityBody.append(derTLV(0x17, Data("350101000000Z".utf8)))
        let validity = derTLV(0x30, validityBody)

        var tbsBody = Data()
        tbsBody.append(Data([0xA0, 0x03, 0x02, 0x01, 0x02])) // v3
        tbsBody.append(derTLV(0x02, Data([serial])))
        tbsBody.append(ecdsaSha256Alg)
        tbsBody.append(name)
        tbsBody.append(validity)
        tbsBody.append(name)
        tbsBody.append(spki)
        let tbs = derTLV(0x30, tbsBody)

        guard let sig = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs as CFData,
            &cfError
        ) as Data? else {
            throw cfError!.takeRetainedValue() as Error
        }
        var sigBitString = Data([0x00])
        sigBitString.append(sig)

        var certBody = Data()
        certBody.append(tbs)
        certBody.append(ecdsaSha256Alg)
        certBody.append(derTLV(0x03, sigBitString))
        let certDER = derTLV(0x30, certBody)
        #expect(SecCertificateCreateWithData(nil, certDER as CFData) != nil)
        return (privateKey, certDER)
    }

    private func appendLengthPrefixed(_ data: inout Data, _ bytes: Data) {
        appendU32(&data, UInt32(bytes.count))
        data.append(bytes)
    }

    private func appendU16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF))
    }

    private func appendU32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8((v >> 24) & 0xFF))
    }
}
