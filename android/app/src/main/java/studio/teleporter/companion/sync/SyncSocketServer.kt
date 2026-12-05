package studio.teleporter.companion.sync

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Process
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

@Serializable
data class SyncSocketRequest(
    val method: String,
    val arg: String? = null,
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
)

/**
 * 4-byte big-endian length-prefixed UTF-8 framing for `localabstract:teleporter_sync`.
 */
object SyncSocketFraming {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = false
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

/**
 * Abstract Unix domain socket server (`localabstract:teleporter_sync`) used as the fallback
 * transport over `adb forward tcp:<ephemeral> localabstract:teleporter_sync` whenever a sync
 * payload exceeds the 256 KB Binder threshold.
 *
 * Enforces `SO_PEERCRED` UID verification on every accepted socket: only `Process.SHELL_UID`
 * (`uid=2000`, USB ADB) and this app's own UID are permitted.
 */
class SyncSocketServer(
    private val socketName: String = SyncProtocolCodec.SOCKET_NAME,
    private val handler: suspend (SyncSocketRequest) -> SyncSocketResponse,
) {
    private val started = AtomicBoolean(false)
    @Volatile
    private var serverSocket: LocalServerSocket? = null

    fun ensureStarted(): String {
        if (started.compareAndSet(false, true)) {
            val server = try {
                LocalServerSocket(socketName)
            } catch (e: IOException) {
                started.set(false)
                throw e
            }
            serverSocket = server

            val thread = Thread(
                { acceptLoop(server) },
                "teleporter-sync-socket",
            )
            thread.isDaemon = true
            thread.start()
        }
        return socketName
    }

    fun stop() {
        started.set(false)
        val current = serverSocket
        serverSocket = null
        runCatching { current?.close() }
    }

    private fun acceptLoop(server: LocalServerSocket) {
        while (started.get()) {
            val client = try {
                server.accept()
            } catch (_: IOException) {
                break
            }
            handleClient(client)
        }
    }

    private fun handleClient(socket: LocalSocket) {
        try {
            socket.soTimeout = SOCKET_TIMEOUT_MS
            val peerUid = socket.peerCredentials.uid
            if (!SyncCallerAccess.isAllowed(callingUid = peerUid, myUid = Process.myUid())) {
                return
            }
            SyncSocketFraming.handleStreamExchange(
                input = socket.inputStream,
                output = socket.outputStream,
                handler = { request -> runBlocking { handler(request) } },
            )
        } catch (_: Exception) {
            // Connection closed or timed out cleanly.
        } finally {
            runCatching { socket.close() }
        }
    }

    companion object {
        private const val SOCKET_TIMEOUT_MS = 30_000
    }
}
