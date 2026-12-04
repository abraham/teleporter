import CryptoKit
import Foundation
import Security

public enum JARVerificationError: Error, Equatable, Sendable {
    case missingManifest
    case missingSignatureFiles
    case multipleSignatureBlocks
    case invalidCMSData(OSStatus)
    case noSignerCertificate
    case fingerprintMismatch(expected: String, actual: String)
    case signatureInvalid(String)
    case manifestDigestMismatch(String)
    case entryDigestMismatch(String)
    case missingEntryDigest(String)
}

public struct VerifiedJAREntry: Equatable, Sendable {
    public let data: Data
    public let signerFingerprintSha256: String
}

/// Cryptographically verifies a signed JAR (`entry.jar` or `index-v1.jar`) against a pinned
/// X.509 certificate SHA-256 fingerprint using Apple Security.framework (`CMSDecoder`) + `CryptoKit`.
public enum JARVerifier {
    public static func verifyAndExtract(
        jarData: Data,
        entryName: String,
        expectedFingerprintSha256: String
    ) throws -> VerifiedJAREntry {
        try verifyInternal(
            jarData: jarData,
            entryName: entryName,
            expectedFingerprintSha256: normalizeFingerprint(expectedFingerprintSha256)
        )
    }

    /// Verifies a signed JAR's CMS signature, `.SF`, and `MANIFEST.MF` integrity without requiring
    /// a pre-pinned fingerprint, returning the verified signer certificate's SHA-256 (used for v1-only APK TOFU inspection).
    public static func verifyAndExtractUnpinned(
        jarData: Data,
        entryName: String
    ) throws -> VerifiedJAREntry {
        try verifyInternal(
            jarData: jarData,
            entryName: entryName,
            expectedFingerprintSha256: nil
        )
    }

    private static func verifyInternal(
        jarData: Data,
        entryName: String,
        expectedFingerprintSha256: String?
    ) throws -> VerifiedJAREntry {
        let archive = try ZIPArchive(data: jarData)

        let maxMetadataSize = 16 * 1024 * 1024

        let manifestData: Data
        do {
            manifestData = try archive.extractData(
                named: "META-INF/MANIFEST.MF",
                maxUncompressedSize: maxMetadataSize
            )
        } catch ZIPArchiveError.entryNotFound {
            throw JARVerificationError.missingManifest
        }

        let sfEntries = archive.entries.filter { entry in
            let upper = entry.name.uppercased()
            return upper.hasPrefix("META-INF/")
                && !entry.name.dropFirst("META-INF/".count).contains("/")
                && upper.hasSuffix(".SF")
        }
        guard !sfEntries.isEmpty else {
            throw JARVerificationError.missingSignatureFiles
        }
        guard sfEntries.count == 1 else {
            throw JARVerificationError.multipleSignatureBlocks
        }
        let sfEntry = sfEntries[0]
        let sfBaseName = String(sfEntry.name.dropLast(3)) // strip ".SF"

        let sigBlockEntries = archive.entries.filter { entry in
            let upper = entry.name.uppercased()
            let baseUpper = sfBaseName.uppercased()
            return upper == "\(baseUpper).RSA" || upper == "\(baseUpper).EC" || upper == "\(baseUpper).DSA"
        }
        guard sigBlockEntries.count == 1 else {
            throw sigBlockEntries.isEmpty
                ? JARVerificationError.missingSignatureFiles
                : JARVerificationError.multipleSignatureBlocks
        }

        let sfData = try archive.extractData(for: sfEntry, maxUncompressedSize: maxMetadataSize)
        let sigBlockData = try archive.extractData(for: sigBlockEntries[0], maxUncompressedSize: maxMetadataSize)

        // 1. Verify CMS/PKCS#7 detached signature over the raw .SF bytes & check pinned cert fingerprint.
        let signerFingerprint = try verifyCMSSignature(
            signatureBlock: sigBlockData,
            detachedContent: sfData,
            expectedFingerprintSha256: expectedFingerprintSha256
        )

        // 2. Verify .SF digests against META-INF/MANIFEST.MF.
        let sfSections = parseJarSections(sfData)
        let manifestSections = parseJarSections(manifestData)
        try verifySignatureFile(sfSections: sfSections, manifestData: manifestData, manifestSections: manifestSections, targetEntry: entryName)

        // 3. Extract target entry and verify its digest against META-INF/MANIFEST.MF.
        let targetData = try archive.extractData(named: entryName)
        guard let targetSection = manifestSections.entries[entryName] else {
            throw JARVerificationError.missingEntryDigest(entryName)
        }
        try verifyDigestAttributes(targetSection.attributes, against: targetData, label: entryName)

        return VerifiedJAREntry(data: targetData, signerFingerprintSha256: signerFingerprint)
    }

    public static func normalizeFingerprint(_ fingerprint: String) -> String {
        fingerprint
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
    }

    private static func verifyCMSSignature(
        signatureBlock: Data,
        detachedContent: Data,
        expectedFingerprintSha256: String?
    ) throws -> String {
        var decoderRef: CMSDecoder?
        var status = CMSDecoderCreate(&decoderRef)
        guard status == errSecSuccess, let decoder = decoderRef else {
            throw JARVerificationError.invalidCMSData(status)
        }

        status = signatureBlock.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return errSecParam }
            return CMSDecoderUpdateMessage(decoder, ptr, raw.count)
        }
        guard status == errSecSuccess else {
            throw JARVerificationError.invalidCMSData(status)
        }

        status = CMSDecoderFinalizeMessage(decoder)
        guard status == errSecSuccess else {
            throw JARVerificationError.invalidCMSData(status)
        }

        status = CMSDecoderSetDetachedContent(decoder, detachedContent as CFData)
        guard status == errSecSuccess else {
            throw JARVerificationError.invalidCMSData(status)
        }

        var numSigners = 0
        status = CMSDecoderGetNumSigners(decoder, &numSigners)
        guard status == errSecSuccess, numSigners == 1 else {
            throw numSigners > 1 ? JARVerificationError.multipleSignatureBlocks : JARVerificationError.noSignerCertificate
        }

        var certRef: SecCertificate?
        status = CMSDecoderCopySignerCert(decoder, 0, &certRef)
        guard status == errSecSuccess, let signerCert = certRef else {
            throw JARVerificationError.noSignerCertificate
        }

        let certDER = SecCertificateCopyData(signerCert) as Data
        let actualFingerprint = sha256Hex(certDER)
        if let expectedFingerprintSha256, actualFingerprint != expectedFingerprintSha256 {
            throw JARVerificationError.fingerprintMismatch(
                expected: expectedFingerprintSha256,
                actual: actualFingerprint
            )
        }

        let policy = SecPolicyCreateBasicX509()
        var signerStatus: CMSSignerStatus = .unsigned
        var trustRef: SecTrust?
        var verifyResult: OSStatus = errSecSuccess

        status = CMSDecoderCopySignerStatus(
            decoder,
            0,
            policy,
            false, // We evaluate trust ourselves with the pinned cert as anchor, after checking cryptographic validity.
            &signerStatus,
            &trustRef,
            &verifyResult
        )
        guard status == errSecSuccess else {
            throw JARVerificationError.invalidCMSData(status)
        }

        // `valid` means the CMS signature cryptographically matched the detached .SF content.
        // With `evaluateSecTrust = false`, `CMSDecoderCopySignerStatus` returns `.valid` iff the
        // cryptographic signature over detachedContent verified against signerCert's public key.
        guard signerStatus == .valid else {
            throw JARVerificationError.signatureInvalid("CMSSignerStatus=\(signerStatus.rawValue), osStatus=\(verifyResult)")
        }

        return actualFingerprint
    }

    private struct ParsedSection {
        let attributes: [String: String]
        let rawBytes: Data
    }

    private struct ParsedManifest {
        let main: ParsedSection
        let entries: [String: ParsedSection]
    }

    private static func verifySignatureFile(
        sfSections: ParsedManifest,
        manifestData: Data,
        manifestSections: ParsedManifest,
        targetEntry: String
    ) throws {
        // Check whole-manifest digest (e.g., SHA-256-Digest-Manifest) if present.
        let wholeManifestDigests = sfSections.main.attributes.filter { $0.key.hasSuffix("-Digest-Manifest") }
        var verifiedManifest = false

        if !wholeManifestDigests.isEmpty {
            for (key, expectedBase64) in wholeManifestDigests {
                let algorithm = String(key.dropLast("-Digest-Manifest".count))
                if let actualBase64 = computeBase64Digest(algorithm: algorithm, data: manifestData) {
                    guard actualBase64 == expectedBase64 else {
                        throw JARVerificationError.manifestDigestMismatch(key)
                    }
                    verifiedManifest = true
                }
            }
        }

        // Also check per-entry section digest in .SF if present (or required when no whole-manifest digest).
        if let sfEntrySection = sfSections.entries[targetEntry] {
            guard let manifestEntrySection = manifestSections.entries[targetEntry] else {
                throw JARVerificationError.missingEntryDigest(targetEntry)
            }
            try verifyDigestAttributes(
                sfEntrySection.attributes,
                against: manifestEntrySection.rawBytes,
                label: "SF:\(targetEntry)"
            )
            verifiedManifest = true
        }

        guard verifiedManifest else {
            throw JARVerificationError.manifestDigestMismatch("No supported manifest digest found in .SF")
        }
    }

    private static func verifyDigestAttributes(
        _ attributes: [String: String],
        against data: Data,
        label: String
    ) throws {
        let digestEntries = attributes.filter { $0.key.hasSuffix("-Digest") }
        var verifiedAny = false

        // Prefer strongest supported digest algorithms; verify every supported digest present.
        for (key, expectedBase64) in digestEntries {
            let algorithm = String(key.dropLast("-Digest".count))
            if let actualBase64 = computeBase64Digest(algorithm: algorithm, data: data) {
                guard actualBase64 == expectedBase64 else {
                    throw JARVerificationError.entryDigestMismatch("\(label) (\(key))")
                }
                verifiedAny = true
            }
        }

        guard verifiedAny else {
            throw JARVerificationError.missingEntryDigest(label)
        }
    }

    private static func computeBase64Digest(algorithm: String, data: Data) -> String? {
        switch algorithm.uppercased() {
        case "SHA-256", "SHA256":
            return Data(SHA256.hash(data: data)).base64EncodedString()
        case "SHA-384", "SHA384":
            return Data(SHA384.hash(data: data)).base64EncodedString()
        case "SHA-512", "SHA512":
            return Data(SHA512.hash(data: data)).base64EncodedString()
        case "SHA1", "SHA-1":
            return Data(Insecure.SHA1.hash(data: data)).base64EncodedString()
        default:
            return nil
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    /// Parses JAR MANIFEST.MF / *.SF sections while preserving exact raw bytes per section
    /// (needed for per-section digest verification in .SF files).
    private static func parseJarSections(_ data: Data) -> ParsedManifest {
        let bytes = [UInt8](data)
        var rawSections: [Data] = []
        var sectionStart = 0
        var i = 0

        while i < bytes.count {
            // Detect blank line separating sections: \r\n\r\n, \n\n, or \r\r
            if i + 3 < bytes.count,
               bytes[i] == 0x0D, bytes[i + 1] == 0x0A, bytes[i + 2] == 0x0D, bytes[i + 3] == 0x0A {
                let end = i + 4
                rawSections.append(Data(bytes[sectionStart..<end]))
                sectionStart = end
                i = end
                continue
            }
            if i + 1 < bytes.count, bytes[i] == 0x0A, bytes[i + 1] == 0x0A {
                let end = i + 2
                rawSections.append(Data(bytes[sectionStart..<end]))
                sectionStart = end
                i = end
                continue
            }
            if i + 1 < bytes.count, bytes[i] == 0x0D, bytes[i + 1] == 0x0D {
                let end = i + 2
                rawSections.append(Data(bytes[sectionStart..<end]))
                sectionStart = end
                i = end
                continue
            }
            i += 1
        }
        if sectionStart < bytes.count {
            rawSections.append(Data(bytes[sectionStart..<bytes.count]))
        }

        let mainRaw = rawSections.first ?? Data()
        let mainSection = ParsedSection(attributes: parseAttributes(mainRaw), rawBytes: mainRaw)

        var entries: [String: ParsedSection] = [:]
        for raw in rawSections.dropFirst() {
            let attrs = parseAttributes(raw)
            if let name = attrs["Name"] {
                entries[name] = ParsedSection(attributes: attrs, rawBytes: raw)
            }
        }

        return ParsedManifest(main: mainSection, entries: entries)
    }

    private static func parseAttributes(_ sectionData: Data) -> [String: String] {
        guard let text = String(data: sectionData, encoding: .utf8) else { return [:] }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: true)

        var unfolded: [String] = []
        for line in rawLines {
            if line.hasPrefix(" "), !unfolded.isEmpty {
                unfolded[unfolded.count - 1].append(String(line.dropFirst()))
            } else {
                unfolded.append(String(line))
            }
        }

        var attrs: [String: String] = [:]
        for line in unfolded {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            attrs[key] = value
        }
        return attrs
    }
}
