package studio.teleporter.companion.data.fdroid

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.security.cert.Certificate
import java.util.jar.JarInputStream
import studio.teleporter.companion.data.scanner.SigningCertExtractor

sealed class FDroidException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidRepositoryUrl(url: String) : FDroidException("Invalid repository URL: $url")
    class HttpError(val url: String, val statusCode: Int) : FDroidException("HTTP $statusCode for $url")
    class IndexNotAvailable : FDroidException("Neither entry.jar nor index-v1.jar is available")
    class JarVerificationFailed(reason: String, cause: Throwable? = null) : FDroidException(reason, cause)
    class FingerprintMismatch(val expected: String, val actual: String) :
        FDroidException("Fingerprint mismatch: expected $expected, got $actual")
    class ChecksumMismatch(val file: String, val expected: String, val actual: String) :
        FDroidException("SHA-256 mismatch for $file: expected $expected, got $actual")
    class SizeMismatch(val file: String, val expected: Long, val actual: Long) :
        FDroidException("Size mismatch for $file: expected $expected, got $actual")
    class TimestampRollback(val previous: Long, val received: Long) :
        FDroidException("Timestamp rollback rejected: previous=$previous, received=$received")
    class TimestampMismatch(val entryTimestamp: Long, val indexTimestamp: Long) :
        FDroidException("Index timestamp $indexTimestamp does not match signed entry timestamp $entryTimestamp")
    class ParseError(reason: String, cause: Throwable? = null) : FDroidException(reason, cause)
}

data class VerifiedJarEntry(
    val bytes: ByteArray,
    val signerFingerprintSha256: String,
)

/**
 * Cryptographically verifies a signed F-Droid JAR (`entry.jar` or `index-v1.jar`) using the JDK's
 * `JarInputStream` signature verifier and enforces an exact match against the pinned repo SHA-256 fingerprint.
 */
object JarVerifier {
    fun verifyAndExtract(
        jarBytes: ByteArray,
        entryName: String,
        expectedFingerprintSha256: String,
    ): VerifiedJarEntry {
        val expectedNorm = SigningCertExtractor.normalizeFingerprint(expectedFingerprintSha256)
        if (expectedNorm.length != 64) {
            throw FDroidException.JarVerificationFailed("Invalid expected SHA-256 fingerprint")
        }

        var extractedBytes: ByteArray? = null
        var verifiedCerts: Array<Certificate>? = null
        var seenCount = 0

        try {
            JarInputStream(ByteArrayInputStream(jarBytes), true).use { jis ->
                val buffer = ByteArray(8192)
                while (true) {
                    val entry = jis.nextJarEntry ?: break
                    if (entry.name == entryName) {
                        seenCount += 1
                        if (seenCount > 1) {
                            throw FDroidException.JarVerificationFailed("Duplicate JAR entry: $entryName")
                        }
                        val out = ByteArrayOutputStream()
                        while (true) {
                            val read = jis.read(buffer)
                            if (read <= 0) break
                            out.write(buffer, 0, read)
                        }
                        // Certificates are populated only after reading the entry stream completely to EOF.
                        extractedBytes = out.toByteArray()
                        verifiedCerts = entry.certificates
                    }
                    jis.closeEntry()
                }
            }
        } catch (e: FDroidException) {
            throw e
        } catch (e: SecurityException) {
            throw FDroidException.JarVerificationFailed("JAR cryptographic verification failed: ${e.message}", e)
        } catch (e: Exception) {
            throw FDroidException.JarVerificationFailed("Malformed JAR archive: ${e.message}", e)
        }

        val bytes = extractedBytes
            ?: throw FDroidException.JarVerificationFailed("Entry '$entryName' not found in JAR")
        val certs = verifiedCerts
        if (certs.isNullOrEmpty()) {
            throw FDroidException.JarVerificationFailed("Entry '$entryName' is unsigned")
        }
        if (certs.size != 1) {
            throw FDroidException.JarVerificationFailed("Expected exactly 1 signer certificate, found ${certs.size}")
        }

        val actualFingerprint = SigningCertExtractor.sha256Hex(certs[0].encoded)
        if (!actualFingerprint.equals(expectedNorm, ignoreCase = true)) {
            throw FDroidException.FingerprintMismatch(expected = expectedNorm, actual = actualFingerprint)
        }

        return VerifiedJarEntry(bytes = bytes, signerFingerprintSha256 = actualFingerprint)
    }
}
