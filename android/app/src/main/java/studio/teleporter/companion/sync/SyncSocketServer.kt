package studio.teleporter.companion.sync

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Process
import java.io.IOException
import java.security.SecureRandom
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.runBlocking

data class SyncSocketSession(
    val socketName: String,
    val sessionToken: String,
)

/**
 * Single-use, mutually authenticated abstract Unix domain socket server
 * (`localabstract:teleporter_sync_<random_hex>`) used as the fallback transport over
 * `adb forward tcp:<ephemeral> localabstract:<socketName>` whenever a sync payload exceeds
 * the 256 KB Binder threshold.
 *
 * Security controls:
 * 1. Fresh high-entropy abstract socket name per session (prevents static-name squatting).
 * 2. `SO_PEERCRED` UID verification (`Process.SHELL_UID` or self UID) on every accepted socket.
 * 3. Per-session random 256-bit bearer token negotiated over the UID-restricted Binder channel,
 *    verified with constant-time comparison and echoed back for mutual authentication.
 * 4. Single-use shutdown after serving one authenticated exchange, plus an idle timeout.
 */
class SyncSocketServer(
    private val handler: suspend (SyncSocketRequest) -> SyncSocketResponse,
    private val idleTimeoutMillis: Long = IDLE_TIMEOUT_MS,
) {
    private val lock = Any()
    private val secureRandom = SecureRandom()
    private val timeoutExecutor = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "teleporter-sync-socket-timer").apply { isDaemon = true }
    }

    private var activeServer: ActiveSession? = null

    private class ActiveSession(
        val socketName: String,
        val sessionToken: String,
        val serverSocket: LocalServerSocket,
        val closed: AtomicBoolean = AtomicBoolean(false),
        var timeoutFuture: ScheduledFuture<*>? = null,
    )

    fun startSession(): SyncSocketSession {
        synchronized(lock) {
            closeSessionLocked(activeServer)
            activeServer = null

            val socketName = "${SyncProtocolCodec.SOCKET_NAME_PREFIX}${randomHex(12)}"
            val sessionToken = randomHex(32)
            val serverSocket = LocalServerSocket(socketName)
            val session = ActiveSession(
                socketName = socketName,
                sessionToken = sessionToken,
                serverSocket = serverSocket,
            )
            session.timeoutFuture = timeoutExecutor.schedule(
                { closeSession(session) },
                idleTimeoutMillis,
                TimeUnit.MILLISECONDS,
            )
            activeServer = session

            val thread = Thread(
                { acceptLoop(session) },
                "teleporter-sync-socket",
            )
            thread.isDaemon = true
            thread.start()

            return SyncSocketSession(socketName = socketName, sessionToken = sessionToken)
        }
    }

    fun stop() {
        synchronized(lock) {
            closeSessionLocked(activeServer)
            activeServer = null
        }
    }

    private fun closeSession(session: ActiveSession) {
        synchronized(lock) {
            closeSessionLocked(session)
            if (activeServer === session) {
                activeServer = null
            }
        }
    }

    private fun closeSessionLocked(session: ActiveSession?) {
        if (session == null) return
        if (session.closed.compareAndSet(false, true)) {
            session.timeoutFuture?.cancel(false)
            runCatching { session.serverSocket.close() }
        }
    }

    private fun acceptLoop(session: ActiveSession) {
        try {
            while (!session.closed.get()) {
                val client = try {
                    session.serverSocket.accept()
                } catch (_: IOException) {
                    break
                }
                val servedAuthenticated = handleClient(client, session.sessionToken)
                if (servedAuthenticated) {
                    break
                }
            }
        } finally {
            closeSession(session)
        }
    }

    private fun handleClient(socket: LocalSocket, expectedToken: String): Boolean {
        var authenticated = false
        try {
            socket.soTimeout = SOCKET_TIMEOUT_MS
            val peerUid = socket.peerCredentials.uid
            if (!SyncCallerAccess.isAllowed(callingUid = peerUid, myUid = Process.myUid())) {
                return false
            }
            SyncSocketFraming.handleStreamExchange(
                input = socket.inputStream,
                output = socket.outputStream,
                handler = { request ->
                    if (!SyncSocketFraming.tokensMatch(expectedToken, request.sessionToken)) {
                        SyncSocketResponse(ok = false, error = "Unauthorized sync socket session")
                    } else {
                        authenticated = true
                        runBlocking { handler(request) }.copy(sessionToken = expectedToken)
                    }
                },
            )
        } catch (_: Exception) {
            // Connection closed or timed out cleanly.
        } finally {
            runCatching { socket.close() }
        }
        return authenticated
    }

    private fun randomHex(byteCount: Int): String {
        val bytes = ByteArray(byteCount)
        secureRandom.nextBytes(bytes)
        val sb = StringBuilder(byteCount * 2)
        for (b in bytes) {
            sb.append(String.format("%02x", b))
        }
        return sb.toString()
    }

    companion object {
        private const val SOCKET_TIMEOUT_MS = 30_000
        private const val IDLE_TIMEOUT_MS = 30_000L
    }
}
