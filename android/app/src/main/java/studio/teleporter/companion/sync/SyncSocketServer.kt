package studio.teleporter.companion.sync

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Process
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.runBlocking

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
