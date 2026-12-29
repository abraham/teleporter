package studio.teleporter.companion.sync

import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

@Serializable
data class SyncSocketRequest(
    val method: String,
    val arg: String? = null,
    val sessionToken: String? = null,
    val expectedRevision: String? = null,
)

@Serializable
data class SyncSocketResponse(
    val ok: Boolean,
    val error: String? = null,
    val protocolVersion: Int? = null,
    val companionVersionCode: Long? = null,
    val advancedProtectionEnabled: Boolean? = null,
    val configBase64: String? = null,
    val appliedUpdatedAt: String? = null,
    val packagesBase64: String? = null,
    val sessionToken: String? = null,
    val configRevision: String? = null,
    val errorCode: String? = null,
)

/**
 * 4-byte big-endian length-prefixed UTF-8 framing for ephemeral `localabstract:teleporter_sync_<nonce>` sockets.
 */
object SyncSocketFraming {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = false
    }

    fun tokensMatch(expected: String, actual: String?): Boolean {
        if (actual.isNullOrEmpty() || expected.isEmpty()) return false
        return MessageDigest.isEqual(
            expected.toByteArray(StandardCharsets.UTF_8),
            actual.toByteArray(StandardCharsets.UTF_8),
        )
    }

    fun writeFrame(output: OutputStream, payload: ByteArray) {
        val len = payload.size
        require(len <= SyncProtocolCodec.MAX_SOCKET_FRAME_BYTES) {
            "Frame exceeds max allowed size ($len bytes)"
        }
        val header = byteArrayOf(
            ((len ushr 24) and 0xFF).toByte(),
            ((len ushr 16) and 0xFF).toByte(),
            ((len ushr 8) and 0xFF).toByte(),
            (len and 0xFF).toByte(),
        )
        output.write(header)
        output.write(payload)
        output.flush()
    }

    fun readFrame(
        input: InputStream,
        maxBytes: Int = SyncProtocolCodec.MAX_SOCKET_FRAME_BYTES,
    ): ByteArray {
        val header = readExact(input, 4)
        val length = ((header[0].toInt() and 0xFF) shl 24) or
            ((header[1].toInt() and 0xFF) shl 16) or
            ((header[2].toInt() and 0xFF) shl 8) or
            (header[3].toInt() and 0xFF)
        if (length < 0 || length > maxBytes) {
            throw IOException("Invalid sync frame length: $length")
        }
        return readExact(input, length)
    }

    fun encodeRequest(request: SyncSocketRequest): ByteArray =
        json.encodeToString(request).toByteArray(StandardCharsets.UTF_8)

    fun decodeRequest(bytes: ByteArray): SyncSocketRequest =
        json.decodeFromString(SyncSocketRequest.serializer(), String(bytes, StandardCharsets.UTF_8))

    fun encodeResponse(response: SyncSocketResponse): ByteArray =
        json.encodeToString(response).toByteArray(StandardCharsets.UTF_8)

    fun decodeResponse(bytes: ByteArray): SyncSocketResponse =
        json.decodeFromString(SyncSocketResponse.serializer(), String(bytes, StandardCharsets.UTF_8))

    fun handleStreamExchange(
        input: InputStream,
        output: OutputStream,
        handler: (SyncSocketRequest) -> SyncSocketResponse,
    ) {
        val response = try {
            val frame = readFrame(input)
            val request = decodeRequest(frame)
            handler(request)
        } catch (e: Exception) {
            SyncSocketResponse(ok = false, error = e.message ?: "Malformed sync socket request")
        }
        writeFrame(output, encodeResponse(response))
    }

    private fun readExact(input: InputStream, count: Int): ByteArray {
        val buf = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val read = input.read(buf, offset, count - offset)
            if (read < 0) {
                throw EOFException("Unexpected EOF after $offset of $count bytes")
            }
            offset += read
        }
        return buf
    }
}
