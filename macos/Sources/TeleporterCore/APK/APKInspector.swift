import CryptoKit
import Foundation

public enum APKInspectionError: Error, Equatable, Sendable {
    case unreadableFile(String)
    case archiveError(ZIPArchiveError)
    case manifestError(BinaryXMLError)
    case signatureError(APKSignatureError)
    case v1SignatureError(JARVerificationError)
}

public struct APKInspectionResult: Equatable, Sendable {
    public let manifest: APKManifestInfo
    public let fileSha256: String
    public let fileSize: Int64
    /// ABIs detected from `lib/<abi>/*.so` entries. Empty means architecture-independent (universal).
    public let nativeABIs: [String]
    /// Highest verified signature scheme version (`3`, `2`, or `1`).
    public let signingSchemeVersion: Int
    /// Uppercase 64-char hex SHA-256 fingerprints of leaf signing certificate(s).
    public let signerSha256s: [String]
    /// Uppercase 64-char hex SHA-256 fingerprints of rotated prior signers (v3).
    public let pastSignerSha256s: [String]

    public var primarySignerSha256: String? {
        signerSha256s.first
    }

    /// Returns true if `expectedSha256` matches the current signer or a v3 rotated prior signer.
    public func matchesSigner(_ expectedSha256: String) -> Bool {
        let normalized = CertificateFingerprint.normalize(expectedSha256)
        return signerSha256s.contains(normalized) || pastSignerSha256s.contains(normalized)
    }
}

/// Pure-Swift local APK inspector used prior to `adb install -r` to verify APK integrity,
/// extract `AndroidManifest.xml` metadata, detect native ABIs, and cryptographically verify
/// APK Signature Scheme v3/v2 signing certificates without Java/JDK or `apksigner`.
public enum APKInspector {
    public static func inspect(url: URL) throws -> APKInspectionResult {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw APKInspectionError.unreadableFile(error.localizedDescription)
        }
        return try inspect(data: data)
    }

    public static func inspect(data: Data) throws -> APKInspectionResult {
        let archive: ZIPArchive
        do {
            archive = try ZIPArchive(data: data)
        } catch let err as ZIPArchiveError {
            throw APKInspectionError.archiveError(err)
        }

        let manifestData: Data
        do {
            manifestData = try archive.extractData(
                named: "AndroidManifest.xml",
                maxUncompressedSize: 16 * 1024 * 1024
            )
        } catch let err as ZIPArchiveError {
            throw APKInspectionError.archiveError(err)
        }

        let manifest: APKManifestInfo
        do {
            manifest = try BinaryXMLParser.parseManifest(from: manifestData)
        } catch let err as BinaryXMLError {
            throw APKInspectionError.manifestError(err)
        }

        let signingSchemeVersion: Int
        let signerSha256s: [String]
        let pastSignerSha256s: [String]

        do {
            let verifiedSig = try APKSigningBlockVerifier.verify(apkData: data, archive: archive)
            signingSchemeVersion = verifiedSig.schemeVersion
            signerSha256s = verifiedSig.signerSha256s
            pastSignerSha256s = verifiedSig.pastSignerSha256s
        } catch APKSignatureError.missingSigningBlock {
            // Fall back to JAR v1 signature verification for legacy v1-only APKs.
            do {
                let verifiedV1 = try JARVerifier.verifyAndExtractUnpinned(
                    jarData: data,
                    entryName: "AndroidManifest.xml"
                )
                signingSchemeVersion = 1
                signerSha256s = [verifiedV1.signerFingerprintSha256]
                pastSignerSha256s = []
            } catch let jarErr as JARVerificationError {
                throw APKInspectionError.v1SignatureError(jarErr)
            } catch let zipErr as ZIPArchiveError {
                throw APKInspectionError.archiveError(zipErr)
            }
        } catch let err as APKSignatureError {
            throw APKInspectionError.signatureError(err)
        }

        let fileSha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let nativeABIs = extractNativeABIs(from: archive)

        return APKInspectionResult(
            manifest: manifest,
            fileSha256: fileSha256,
            fileSize: Int64(data.count),
            nativeABIs: nativeABIs,
            signingSchemeVersion: signingSchemeVersion,
            signerSha256s: signerSha256s,
            pastSignerSha256s: pastSignerSha256s
        )
    }

    private static func extractNativeABIs(from archive: ZIPArchive) -> [String] {
        var abis: Set<String> = []
        for entry in archive.entries {
            guard entry.name.hasPrefix("lib/"), entry.name.hasSuffix(".so") else { continue }
            let parts = entry.name.split(separator: "/")
            if parts.count == 3 {
                abis.insert(String(parts[1]))
            }
        }
        return abis.sorted()
    }
}
