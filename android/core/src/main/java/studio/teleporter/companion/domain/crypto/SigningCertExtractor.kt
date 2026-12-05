package studio.teleporter.companion.domain.crypto

import java.security.MessageDigest

object SigningCertExtractor {
    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return buildString(digest.size * 2) {
            for (b in digest) {
                append(String.format("%02X", b))
            }
        }
    }

    fun normalizeFingerprint(raw: String): String =
        raw.replace(":", "").replace(" ", "").trim().uppercase()

    /**
     * Computes uppercase 64-char SHA-256 digests for current leaf signers and rotated past signers
     * (deduplicated, with current signers excluded from the past-signers list).
     */
    fun extractSha256Digests(
        currentCertBytes: List<ByteArray>,
        historyCertBytes: List<ByteArray> = emptyList(),
    ): Pair<List<String>, List<String>> {
        val current = currentCertBytes.map(::sha256Hex).distinct()
        val currentSet = current.toSet()
        val past = historyCertBytes
            .map(::sha256Hex)
            .distinct()
            .filter { it !in currentSet }
        return current to past
    }
}
