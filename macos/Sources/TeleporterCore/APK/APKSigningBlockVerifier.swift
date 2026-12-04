import CryptoKit
import Foundation
import Security

public enum APKSignatureError: Error, Equatable, Sendable {
    case missingSigningBlock
    case malformedSigningBlock(String)
    case noSupportedSchemeBlock
    case noSigners
    case unsupportedSignatureAlgorithm(UInt32)
    case invalidCertificate
    case signatureVerificationFailed(String)
    case invalidProofOfRotation(String)
    case digestMismatch(algorithmID: UInt32)
    case noMatchingDigest
    case sdkRangeMismatch
}

public struct VerifiedAPKSignature: Equatable, Sendable {
    /// 3 for APK Signature Scheme v3, 2 for APK Signature Scheme v2.
    public let schemeVersion: Int
    /// Uppercase 64-char hex SHA-256 fingerprints of the leaf signing certificate(s).
    public let signerSha256s: [String]
    /// Uppercase 64-char hex SHA-256 fingerprints of rotated prior signing certificates (v3 proof-of-rotation).
    public let pastSignerSha256s: [String]
}

/// Pure-Swift cryptographic verifier and signer-certificate extractor for
/// **APK Signature Scheme v2** (`0x7109871a`) and **v3** (`0xf05368c0`).
///
/// Verifies both:
/// 1. Each signer's cryptographic signature over `signedData` via `Security.framework` (`SecKeyVerifySignature`).
/// 2. The whole-APK 1 MiB chunked content digest over ZIP contents, Central Directory, and EOCD.
public enum APKSigningBlockVerifier {
    private static let signingBlockMagic = Data("APK Sig Block 42".utf8)
    private static let v2BlockID: UInt32 = 0x7109_871A
    private static let v3BlockID: UInt32 = 0xF053_68C0
    private static let v3ProofOfRotationAttrID: UInt32 = 0x3BA0_6F8C
    private static let chunkSize = 1_048_576 // 1 MiB

    private enum SupportedAlgorithm {
        case rsaPssSha256      // 0x0101
        case rsaPssSha512      // 0x0102
        case rsaPkcs1Sha256    // 0x0103
        case rsaPkcs1Sha512    // 0x0104
        case ecdsaSha256       // 0x0201
        case ecdsaSha512       // 0x0202

        init?(id: UInt32) {
            switch id {
            case 0x0101: self = .rsaPssSha256
            case 0x0102: self = .rsaPssSha512
            case 0x0103: self = .rsaPkcs1Sha256
            case 0x0104: self = .rsaPkcs1Sha512
            case 0x0201: self = .ecdsaSha256
            case 0x0202: self = .ecdsaSha512
            default: return nil
            }
        }

        var secKeyAlgorithm: SecKeyAlgorithm {
            switch self {
            case .rsaPssSha256: return .rsaSignatureMessagePSSSHA256
            case .rsaPssSha512: return .rsaSignatureMessagePSSSHA512
            case .rsaPkcs1Sha256: return .rsaSignatureMessagePKCS1v15SHA256
            case .rsaPkcs1Sha512: return .rsaSignatureMessagePKCS1v15SHA512
            case .ecdsaSha256: return .ecdsaSignatureMessageX962SHA256
            case .ecdsaSha512: return .ecdsaSignatureMessageX962SHA512
            }
        }

        var isSHA512: Bool {
            switch self {
            case .rsaPssSha512, .rsaPkcs1Sha512, .ecdsaSha512: return true
            case .rsaPssSha256, .rsaPkcs1Sha256, .ecdsaSha256: return false
            }
        }

        var strengthRank: Int {
            switch self {
            case .ecdsaSha512: return 6
            case .rsaPssSha512: return 5
            case .rsaPkcs1Sha512: return 4
            case .ecdsaSha256: return 3
            case .rsaPssSha256: return 2
            case .rsaPkcs1Sha256: return 1
            }
        }
    }

    public static func verify(apkData: Data, archive: ZIPArchive) throws -> VerifiedAPKSignature {
        let cdOffset = archive.centralDirectoryOffset
        let eocdOffset = archive.endOfCentralDirectoryOffset

        // APK Signing Block footer: 8-byte size + 16-byte magic immediately preceding Central Directory.
        guard cdOffset >= 32 else {
            throw APKSignatureError.missingSigningBlock
        }
        let magicStart = cdOffset - 16
        guard apkData.subdata(in: magicStart..<cdOffset) == signingBlockMagic else {
            throw APKSignatureError.missingSigningBlock
        }

        let footerSize = readUInt64(apkData, at: cdOffset - 24)
        guard footerSize >= 24, footerSize <= UInt64(cdOffset - 8) else {
            throw APKSignatureError.malformedSigningBlock("Invalid signing block footer size")
        }
        let totalBlockSize = Int(footerSize) + 8
        let signingBlockOffset = cdOffset - totalBlockSize
        let headerSize = readUInt64(apkData, at: signingBlockOffset)
        guard headerSize == footerSize else {
            throw APKSignatureError.malformedSigningBlock("Header and footer block sizes do not match")
        }

        // Parse ID-value pairs inside the APK Signing Block.
        var pairs: [UInt32: Data] = [:]
        var cursor = signingBlockOffset + 8
        let pairsEnd = cdOffset - 24

        while cursor < pairsEnd {
            guard cursor + 12 <= pairsEnd else {
                throw APKSignatureError.malformedSigningBlock("Truncated ID-value pair")
            }
            let pairLen = readUInt64(apkData, at: cursor)
            cursor += 8
            guard pairLen >= 4, cursor + Int(pairLen) <= pairsEnd else {
                throw APKSignatureError.malformedSigningBlock("ID-value pair exceeds block bounds")
            }
            let blockID = readUInt32(apkData, at: cursor)
            cursor += 4
            let valueLen = Int(pairLen) - 4
            pairs[blockID] = apkData.subdata(in: cursor..<(cursor + valueLen))
            cursor += valueLen
        }

        // Prefer APK Signature Scheme v3 when present, falling back to v2.
        if let v3Block = pairs[v3BlockID] {
            return try verifySchemeBlock(
                blockData: v3Block,
                schemeVersion: 3,
                apkData: apkData,
                signingBlockOffset: signingBlockOffset,
                cdOffset: cdOffset,
                eocdOffset: eocdOffset
            )
        }
        if let v2Block = pairs[v2BlockID] {
            return try verifySchemeBlock(
                blockData: v2Block,
                schemeVersion: 2,
                apkData: apkData,
                signingBlockOffset: signingBlockOffset,
                cdOffset: cdOffset,
                eocdOffset: eocdOffset
            )
        }

        throw APKSignatureError.noSupportedSchemeBlock
    }

    private static func verifySchemeBlock(
        blockData: Data,
        schemeVersion: Int,
        apkData: Data,
        signingBlockOffset: Int,
        cdOffset: Int,
        eocdOffset: Int
    ) throws -> VerifiedAPKSignature {
        var blockReader = ByteReader(blockData)
        let signersBytes = try blockReader.readLengthPrefixedData()
        var signersReader = ByteReader(signersBytes)

        var signerFingerprints: [String] = []
        var pastFingerprints: [String] = []
        var cachedChunkedSHA256: Data?
        var cachedChunkedSHA512: Data?

        while !signersReader.isAtEnd {
            let signerBytes = try signersReader.readLengthPrefixedData()
            var sr = ByteReader(signerBytes)

            let signedData = try sr.readLengthPrefixedData()
            let outerMinSDK: UInt32? = (schemeVersion == 3) ? try sr.readUInt32() : nil
            let outerMaxSDK: UInt32? = (schemeVersion == 3) ? try sr.readUInt32() : nil
            let signaturesBytes = try sr.readLengthPrefixedData()
            let outerPublicKeySPKI = try sr.readLengthPrefixedData()

            // Parse signatures
            var sigReader = ByteReader(signaturesBytes)
            var bestSig: (id: UInt32, alg: SupportedAlgorithm, bytes: Data)?
            var firstUnsupportedID: UInt32?

            while !sigReader.isAtEnd {
                let entry = try sigReader.readLengthPrefixedData()
                var er = ByteReader(entry)
                let algID = try er.readUInt32()
                let sigBytes = try er.readLengthPrefixedData()
                if let alg = SupportedAlgorithm(id: algID) {
                    if bestSig == nil || alg.strengthRank > bestSig!.alg.strengthRank {
                        bestSig = (algID, alg, sigBytes)
                    }
                } else if firstUnsupportedID == nil {
                    firstUnsupportedID = algID
                }
            }

            guard let chosenSig = bestSig else {
                throw APKSignatureError.unsupportedSignatureAlgorithm(firstUnsupportedID ?? 0)
            }

            // Parse signedData
            var sd = ByteReader(signedData)
            let digestsBytes = try sd.readLengthPrefixedData()
            let certsBytes = try sd.readLengthPrefixedData()

            if schemeVersion == 3 {
                let innerMinSDK = try sd.readUInt32()
                let innerMaxSDK = try sd.readUInt32()
                guard innerMinSDK == outerMinSDK, innerMaxSDK == outerMaxSDK else {
                    throw APKSignatureError.sdkRangeMismatch
                }
            }

            // Extract certificates (first is leaf signing cert).
            var certReader = ByteReader(certsBytes)
            guard !certReader.isAtEnd else {
                throw APKSignatureError.invalidCertificate
            }
            let leafCertDER = try certReader.readLengthPrefixedData()
            // Verify outer SPKI matches the SubjectPublicKeyInfo embedded in the leaf X.509 certificate.
            guard !outerPublicKeySPKI.isEmpty,
                  leafCertDER.range(of: outerPublicKeySPKI) != nil,
                  let secCert = SecCertificateCreateWithData(nil, leafCertDER as CFData),
                  let publicKey = SecCertificateCopyKey(secCert) else {
                throw APKSignatureError.invalidCertificate
            }

            // 1. Cryptographically verify signature over `signedData`.
            var cfError: Unmanaged<CFError>?
            let sigOK = SecKeyVerifySignature(
                publicKey,
                chosenSig.alg.secKeyAlgorithm,
                signedData as CFData,
                chosenSig.bytes as CFData,
                &cfError
            )
            guard sigOK else {
                let reason = cfError?.takeRetainedValue().localizedDescription ?? "SecKeyVerifySignature failed"
                throw APKSignatureError.signatureVerificationFailed(reason)
            }

            // 2. Verify whole-APK chunked digest matching the chosen signature algorithm.
            var digestReader = ByteReader(digestsBytes)
            var matchedDigest: Data?
            while !digestReader.isAtEnd {
                let entry = try digestReader.readLengthPrefixedData()
                var dr = ByteReader(entry)
                let algID = try dr.readUInt32()
                let digestBytes = try dr.readLengthPrefixedData()
                if algID == chosenSig.id {
                    matchedDigest = digestBytes
                    break
                }
            }
            guard let expectedDigest = matchedDigest else {
                throw APKSignatureError.noMatchingDigest
            }

            let actualDigest: Data
            if chosenSig.alg.isSHA512 {
                if let cached = cachedChunkedSHA512 {
                    actualDigest = cached
                } else {
                    let computed = computeWholeAPKDigest(
                        apkData: apkData,
                        signingBlockOffset: signingBlockOffset,
                        cdOffset: cdOffset,
                        eocdOffset: eocdOffset,
                        useSHA512: true
                    )
                    cachedChunkedSHA512 = computed
                    actualDigest = computed
                }
            } else {
                if let cached = cachedChunkedSHA256 {
                    actualDigest = cached
                } else {
                    let computed = computeWholeAPKDigest(
                        apkData: apkData,
                        signingBlockOffset: signingBlockOffset,
                        cdOffset: cdOffset,
                        eocdOffset: eocdOffset,
                        useSHA512: false
                    )
                    cachedChunkedSHA256 = computed
                    actualDigest = computed
                }
            }

            guard actualDigest == expectedDigest else {
                throw APKSignatureError.digestMismatch(algorithmID: chosenSig.id)
            }

            let leafFingerprint = sha256Hex(leafCertDER)
            signerFingerprints.append(leafFingerprint)

            // 3. Optional v3 proof-of-rotation past signers (cryptographically verified lineage).
            if schemeVersion == 3, !sd.isAtEnd {
                let attrsBytes = try sd.readLengthPrefixedData()
                let verifiedPast = try verifyV3ProofOfRotation(
                    from: attrsBytes,
                    currentLeafCertDER: leafCertDER
                )
                for fp in verifiedPast where !pastFingerprints.contains(fp) {
                    pastFingerprints.append(fp)
                }
            }
        }

        guard !signerFingerprints.isEmpty else {
            throw APKSignatureError.noSigners
        }

        return VerifiedAPKSignature(
            schemeVersion: schemeVersion,
            signerSha256s: signerFingerprints,
            pastSignerSha256s: pastFingerprints
        )
    }

    /// Cryptographically verifies the APK Signature Scheme v3 `proof-of-rotation` attribute (`0x3BA06F8C`).
    ///
    /// Matches AOSP `ApkSigningBlockUtils.verifyProofOfRotationStruct` + `ApkSignatureSchemeV3Verifier`:
    /// - Rejects duplicate or malformed proof-of-rotation records.
    /// - Verifies each level's signature over `signedData` using the previous level's public key
    ///   and confirms algorithm ID continuity.
    /// - Rejects duplicate certificates and verifies the terminal certificate equals `currentLeafCertDER`.
    /// - Returns SHA-256 fingerprints of all verified predecessor certificates (excluding the terminal leaf).
    static func verifyV3ProofOfRotation(
        from attributesData: Data,
        currentLeafCertDER: Data
    ) throws -> [String] {
        var reader = ByteReader(attributesData)
        var verifiedPastFingerprints: [String]?

        while !reader.isAtEnd {
            let attr = try reader.readLengthPrefixedData()
            var ar = ByteReader(attr)
            let attrID = try ar.readUInt32()
            guard attrID == v3ProofOfRotationAttrID else { continue }

            guard verifiedPastFingerprints == nil else {
                throw APKSignatureError.invalidProofOfRotation("Encountered multiple proof-of-rotation records")
            }

            let version = try ar.readUInt32()
            guard version == 1 else {
                throw APKSignatureError.invalidProofOfRotation("Unsupported proof-of-rotation version \(version)")
            }

            var levelCount = 0
            var lastPublicKey: SecKey?
            var lastSigAlgorithmID: UInt32 = 0
            var seenCerts: Set<Data> = []
            var lineageCerts: [Data] = []

            while !ar.isAtEnd {
                levelCount += 1
                let levelData = try ar.readLengthPrefixedData()
                var levelReader = ByteReader(levelData)

                let signedNode = try levelReader.readLengthPrefixedData()
                _ = try levelReader.readUInt32() // flags
                let nextSigAlgorithmID = try levelReader.readUInt32()
                let signature = try levelReader.readLengthPrefixedData()
                guard levelReader.isAtEnd else {
                    throw APKSignatureError.invalidProofOfRotation("Trailing data in proof-of-rotation level #\(levelCount)")
                }

                if let prevPublicKey = lastPublicKey {
                    guard let alg = SupportedAlgorithm(id: lastSigAlgorithmID) else {
                        throw APKSignatureError.unsupportedSignatureAlgorithm(lastSigAlgorithmID)
                    }
                    var cfError: Unmanaged<CFError>?
                    let ok = SecKeyVerifySignature(
                        prevPublicKey,
                        alg.secKeyAlgorithm,
                        signedNode as CFData,
                        signature as CFData,
                        &cfError
                    )
                    guard ok else {
                        let reason = cfError?.takeRetainedValue().localizedDescription ?? "SecKeyVerifySignature failed"
                        throw APKSignatureError.invalidProofOfRotation(
                            "Signature verification failed at lineage level #\(levelCount): \(reason)"
                        )
                    }
                }

                var nodeReader = ByteReader(signedNode)
                let certDER = try nodeReader.readLengthPrefixedData()
                let signedSigAlgorithmID = try nodeReader.readUInt32()
                guard nodeReader.isAtEnd else {
                    throw APKSignatureError.invalidProofOfRotation("Trailing data in signed node at level #\(levelCount)")
                }

                if lastPublicKey != nil, signedSigAlgorithmID != lastSigAlgorithmID {
                    throw APKSignatureError.invalidProofOfRotation(
                        "Signing algorithm ID mismatch at lineage level #\(levelCount)"
                    )
                }

                guard let secCert = SecCertificateCreateWithData(nil, certDER as CFData),
                      let publicKey = SecCertificateCopyKey(secCert) else {
                    throw APKSignatureError.invalidCertificate
                }

                guard seenCerts.insert(certDER).inserted else {
                    throw APKSignatureError.invalidProofOfRotation(
                        "Duplicate certificate in proof-of-rotation at level #\(levelCount)"
                    )
                }

                lineageCerts.append(certDER)
                lastPublicKey = publicKey
                lastSigAlgorithmID = nextSigAlgorithmID
            }

            guard !lineageCerts.isEmpty else {
                throw APKSignatureError.invalidProofOfRotation("Empty proof-of-rotation lineage")
            }
            guard lineageCerts.last == currentLeafCertDER else {
                throw APKSignatureError.invalidProofOfRotation(
                    "Terminal certificate in proof-of-rotation does not match APK signing certificate"
                )
            }

            verifiedPastFingerprints = lineageCerts.dropLast().map(sha256Hex)
        }

        return verifiedPastFingerprints ?? []
    }

    /// Computes the APK Signature Scheme v2/v3 1 MiB chunked Merkle-root digest over:
    /// 1) ZIP contents (`0..<signingBlockOffset`)
    /// 2) ZIP Central Directory (`cdOffset..<eocdOffset`)
    /// 3) ZIP EOCD (`eocdOffset..<end`) with its Central Directory offset field set to `signingBlockOffset`.
    private static func computeWholeAPKDigest(
        apkData: Data,
        signingBlockOffset: Int,
        cdOffset: Int,
        eocdOffset: Int,
        useSHA512: Bool
    ) -> Data {
        var patchedEOCD = Data(apkData[eocdOffset..<apkData.count])
        let patchedOffset = UInt32(signingBlockOffset)
        patchedEOCD[16] = UInt8(patchedOffset & 0xFF)
        patchedEOCD[17] = UInt8((patchedOffset >> 8) & 0xFF)
        patchedEOCD[18] = UInt8((patchedOffset >> 16) & 0xFF)
        patchedEOCD[19] = UInt8((patchedOffset >> 24) & 0xFF)

        // Use zero-copy Data slices over the (potentially memory-mapped) APK buffer.
        let sections: [Data] = [
            apkData[0..<signingBlockOffset],
            apkData[cdOffset..<eocdOffset],
            patchedEOCD,
        ]

        var chunkDigests = Data()
        var totalChunks: UInt32 = 0

        for section in sections {
            if section.isEmpty { continue }
            var cursor = section.startIndex
            while cursor < section.endIndex {
                let end = min(cursor + chunkSize, section.endIndex)
                let slice = section[cursor..<end]
                let len = UInt32(slice.count)

                var prefix = Data(capacity: 5)
                prefix.append(0xA5)
                prefix.append(UInt8(len & 0xFF))
                prefix.append(UInt8((len >> 8) & 0xFF))
                prefix.append(UInt8((len >> 16) & 0xFF))
                prefix.append(UInt8((len >> 24) & 0xFF))

                if useSHA512 {
                    var hasher = SHA512()
                    hasher.update(data: prefix)
                    hasher.update(data: slice)
                    chunkDigests.append(contentsOf: hasher.finalize())
                } else {
                    var hasher = SHA256()
                    hasher.update(data: prefix)
                    hasher.update(data: slice)
                    chunkDigests.append(contentsOf: hasher.finalize())
                }

                totalChunks += 1
                cursor = end
            }
        }

        var topPrefix = Data(capacity: 5)
        topPrefix.append(0x5A)
        topPrefix.append(UInt8(totalChunks & 0xFF))
        topPrefix.append(UInt8((totalChunks >> 8) & 0xFF))
        topPrefix.append(UInt8((totalChunks >> 16) & 0xFF))
        topPrefix.append(UInt8((totalChunks >> 24) & 0xFF))

        if useSHA512 {
            var hasher = SHA512()
            hasher.update(data: topPrefix)
            hasher.update(data: chunkDigests)
            return Data(hasher.finalize())
        } else {
            var hasher = SHA256()
            hasher.update(data: topPrefix)
            hasher.update(data: chunkDigests)
            return Data(hasher.finalize())
        }
    }

    private struct ByteReader {
        private let data: Data
        private var cursor: Int = 0

        init(_ data: Data) {
            self.data = data
        }

        var isAtEnd: Bool { cursor >= data.count }

        mutating func readUInt32() throws -> UInt32 {
            guard cursor + 4 <= data.count else {
                throw APKSignatureError.malformedSigningBlock("Unexpected EOF reading UInt32")
            }
            let value = APKSigningBlockVerifier.readUInt32(data, at: cursor)
            cursor += 4
            return value
        }

        mutating func readLengthPrefixedData() throws -> Data {
            let length = Int(try readUInt32())
            guard length >= 0, cursor + length <= data.count else {
                throw APKSignatureError.malformedSigningBlock("Length-prefixed field exceeds bounds")
            }
            let slice = data.subdata(in: cursor..<(cursor + length))
            cursor += length
            return slice
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let low = UInt64(readUInt32(data, at: offset))
        let high = UInt64(readUInt32(data, at: offset + 4))
        return low | (high << 32)
    }
}
