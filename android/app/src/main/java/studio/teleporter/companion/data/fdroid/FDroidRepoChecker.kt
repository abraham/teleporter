package studio.teleporter.companion.data.fdroid

import java.io.ByteArrayInputStream
import java.io.Closeable
import java.io.FilterInputStream
import java.io.InputStream
import java.net.URI
import java.nio.charset.StandardCharsets
import java.security.DigestInputStream
import java.security.MessageDigest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import okhttp3.OkHttpClient
import okhttp3.Request
import studio.teleporter.companion.sync.FDroidRepoConfig

class FDroidHttpResponse(
    val statusCode: Int,
    val bodyStream: InputStream,
) : Closeable {
    override fun close() {
        bodyStream.close()
    }
}

interface FDroidHttpClient {
    suspend fun get(url: String): FDroidHttpResponse
}

class OkHttpFDroidClient(
    private val client: OkHttpClient = OkHttpClient(),
) : FDroidHttpClient {
    override suspend fun get(url: String): FDroidHttpResponse = withContext(Dispatchers.IO) {
        val request = Request.Builder().url(url).get().build()
        val response = client.newCall(request).execute()
        val stream = response.body?.byteStream() ?: ByteArrayInputStream(ByteArray(0))
        FDroidHttpResponse(statusCode = response.code, bodyStream = stream)
    }
}

data class FDroidCheckState(
    val timestamp: Long,
    val filteredIndexV2Json: JsonObject? = null,
    val coveredPackages: Set<String> = emptySet(),
)

sealed class FDroidSyncOutcome {
    data class NotModified(val timestamp: Long) : FDroidSyncOutcome()
    data class Updated(
        val index: FDroidFilteredIndex,
        val filteredIndexV2Json: JsonObject?,
        val coveredPackages: Set<String>,
        val usedDiff: Boolean,
    ) : FDroidSyncOutcome()
}

/**
 * Memory-efficient F-Droid repository checker for Android background workers:
 * - Verifies `entry.jar` signature & pinned repo fingerprint via `JarVerifier`
 * - Enforces timestamp rollback protection
 * - Applies incremental RFC 7396 diffs when available and all installed packages are covered
 * - Otherwise streams `index-v2.json` through a single-pass SHA-256 `DigestInputStream`, skipping non-installed apps
 * - Falls back to signed `index-v1.jar` when `entry.jar` returns 404.
 */
class FDroidRepoChecker(
    private val httpClient: FDroidHttpClient = OkHttpFDroidClient(),
) {
    private val json = Json { ignoreUnknownKeys = true }

    suspend fun check(
        repo: FDroidRepoConfig,
        installedPackages: Set<String>,
        previousState: FDroidCheckState? = null,
    ): FDroidSyncOutcome {
        val baseUrl = validateBaseUrl(repo.url)
        val entryUrl = resolveUrl(baseUrl, "/entry.jar")

        httpClient.get(entryUrl).use { response ->
            return when (response.statusCode) {
                200 -> checkV2(
                    entryJarBytes = response.bodyStream.readBytes(),
                    baseUrl = baseUrl,
                    expectedFingerprint = repo.fingerprintSha256,
                    installedPackages = installedPackages,
                    previousState = previousState,
                )
                404 -> checkV1(
                    baseUrl = baseUrl,
                    expectedFingerprint = repo.fingerprintSha256,
                    installedPackages = installedPackages,
                    previousState = previousState,
                )
                else -> throw FDroidException.HttpError(entryUrl, response.statusCode)
            }
        }
    }

    private suspend fun checkV2(
        entryJarBytes: ByteArray,
        baseUrl: String,
        expectedFingerprint: String,
        installedPackages: Set<String>,
        previousState: FDroidCheckState?,
    ): FDroidSyncOutcome {
        val verifiedEntry = JarVerifier.verifyAndExtract(
            jarBytes = entryJarBytes,
            entryName = "entry.json",
            expectedFingerprintSha256 = expectedFingerprint,
        )

        val entry = try {
            json.decodeFromString(
                FDroidEntry.serializer(),
                String(verifiedEntry.bytes, StandardCharsets.UTF_8),
            )
        } catch (e: Exception) {
            throw FDroidException.ParseError("Failed to decode entry.json: ${e.message}", e)
        }

        if (previousState != null) {
            if (entry.timestamp < previousState.timestamp) {
                throw FDroidException.TimestampRollback(previousState.timestamp, entry.timestamp)
            }
            val coversAllInstalled = previousState.coveredPackages.containsAll(installedPackages)
            if (entry.timestamp == previousState.timestamp && coversAllInstalled) {
                return FDroidSyncOutcome.NotModified(entry.timestamp)
            }

            // Incremental diff path if previous filtered snapshot covers all installed packages and diff exists.
            val diffMeta = entry.diffs?.get(previousState.timestamp.toString())
            if (diffMeta != null && previousState.filteredIndexV2Json != null && coversAllInstalled) {
                val diffUrl = resolveUrl(baseUrl, diffMeta.name)
                val diffBytes = httpClient.get(diffUrl).use { resp ->
                    if (resp.statusCode != 200) throw FDroidException.HttpError(diffUrl, resp.statusCode)
                    resp.bodyStream.readBytes()
                }
                verifyBytesIntegrity(diffBytes, diffMeta)

                val merged = FDroidStreamingParsers.applyV2Diff(
                    previousFilteredRoot = previousState.filteredIndexV2Json,
                    diffJsonString = String(diffBytes, StandardCharsets.UTF_8),
                    installedPackages = installedPackages,
                )
                if (merged.index.timestamp != entry.timestamp) {
                    throw FDroidException.TimestampMismatch(entry.timestamp, merged.index.timestamp)
                }
                return FDroidSyncOutcome.Updated(
                    index = merged.index,
                    filteredIndexV2Json = merged.filteredRawJson,
                    coveredPackages = installedPackages,
                    usedDiff = true,
                )
            }
        }

        // Full streaming index-v2.json path: hash & filter in a single pass!
        val indexUrl = resolveUrl(baseUrl, entry.index.name)
        httpClient.get(indexUrl).use { resp ->
            if (resp.statusCode != 200) throw FDroidException.HttpError(indexUrl, resp.statusCode)

            val sha256 = MessageDigest.getInstance("SHA-256")
            val counting = CountingInputStream(resp.bodyStream)
            val digestStream = DigestInputStream(counting, sha256)

            val streamed = FDroidStreamingParsers.parseV2Streaming(digestStream, installedPackages)
            // Drain any trailing whitespace bytes so DigestInputStream hashes the entire file.
            val drainBuf = ByteArray(1024)
            while (digestStream.read(drainBuf) > 0) {
                // no-op
            }

            val actualSize = counting.bytesRead
            val expectedSize = entry.index.size
            if (expectedSize != null && actualSize != expectedSize) {
                throw FDroidException.SizeMismatch(entry.index.name, expectedSize, actualSize)
            }
            val actualSha = toLowerHex(sha256.digest())
            val expectedSha = entry.index.sha256.lowercase()
            if (actualSha != expectedSha) {
                throw FDroidException.ChecksumMismatch(entry.index.name, expectedSha, actualSha)
            }
            if (streamed.index.timestamp != entry.timestamp) {
                throw FDroidException.TimestampMismatch(entry.timestamp, streamed.index.timestamp)
            }

            return FDroidSyncOutcome.Updated(
                index = streamed.index,
                filteredIndexV2Json = streamed.filteredRawJson,
                coveredPackages = installedPackages,
                usedDiff = false,
            )
        }
    }

    private suspend fun checkV1(
        baseUrl: String,
        expectedFingerprint: String,
        installedPackages: Set<String>,
        previousState: FDroidCheckState?,
    ): FDroidSyncOutcome {
        val v1Url = resolveUrl(baseUrl, "/index-v1.jar")
        val jarBytes = httpClient.get(v1Url).use { resp ->
            if (resp.statusCode == 404) throw FDroidException.IndexNotAvailable()
            if (resp.statusCode != 200) throw FDroidException.HttpError(v1Url, resp.statusCode)
            resp.bodyStream.readBytes()
        }

        val verified = JarVerifier.verifyAndExtract(
            jarBytes = jarBytes,
            entryName = "index-v1.json",
            expectedFingerprintSha256 = expectedFingerprint,
        )

        val parsed = FDroidStreamingParsers.parseV1Streaming(
            inputStream = ByteArrayInputStream(verified.bytes),
            installedPackages = installedPackages,
        )

        if (previousState != null) {
            if (parsed.timestamp < previousState.timestamp) {
                throw FDroidException.TimestampRollback(previousState.timestamp, parsed.timestamp)
            }
            if (parsed.timestamp == previousState.timestamp && previousState.coveredPackages.containsAll(installedPackages)) {
                return FDroidSyncOutcome.NotModified(parsed.timestamp)
            }
        }

        return FDroidSyncOutcome.Updated(
            index = parsed,
            filteredIndexV2Json = null,
            coveredPackages = installedPackages,
            usedDiff = false,
        )
    }

    private fun verifyBytesIntegrity(bytes: ByteArray, meta: FDroidIndexFile) {
        if (meta.size != null && bytes.size.toLong() != meta.size) {
            throw FDroidException.SizeMismatch(meta.name, meta.size, bytes.size.toLong())
        }
        val actualSha = toLowerHex(MessageDigest.getInstance("SHA-256").digest(bytes))
        val expectedSha = meta.sha256.lowercase()
        if (actualSha != expectedSha) {
            throw FDroidException.ChecksumMismatch(meta.name, expectedSha, actualSha)
        }
    }

    private fun validateBaseUrl(raw: String): String {
        val trimmed = raw.trim()
        val uri = runCatching { URI(trimmed) }.getOrNull()
            ?: throw FDroidException.InvalidRepositoryUrl(raw)
        val scheme = uri.scheme?.lowercase()
        val host = uri.host?.lowercase()
        if (host.isNullOrEmpty()) throw FDroidException.InvalidRepositoryUrl(raw)
        val valid = scheme == "https" ||
            (scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1"))
        if (!valid) throw FDroidException.InvalidRepositoryUrl(raw)
        return trimmed.trimEnd('/')
    }

    private fun resolveUrl(baseUrl: String, relativePath: String): String {
        val cleanRel = if (relativePath.startsWith("/")) relativePath else "/$relativePath"
        return "$baseUrl$cleanRel"
    }

    private fun toLowerHex(bytes: ByteArray): String = buildString(bytes.size * 2) {
        for (b in bytes) append(String.format("%02x", b))
    }

    private class CountingInputStream(input: InputStream) : FilterInputStream(input) {
        var bytesRead: Long = 0L
            private set

        override fun read(): Int {
            val b = super.read()
            if (b != -1) bytesRead += 1
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = super.read(b, off, len)
            if (n > 0) bytesRead += n
            return n
        }
    }
}
