package studio.teleporter.companion.fdroid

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
