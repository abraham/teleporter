package studio.teleporter.companion.sync

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.Process
import kotlinx.coroutines.runBlocking
import studio.teleporter.companion.TeleporterApplication

/**
 * Local USB-ADB sync endpoint (`content://studio.teleporter.companion.sync/config`).
 *
 * Strictly restricted to `Process.SHELL_UID` (`uid=2000`, USB ADB) and this app's own UID;
 * every entry point rejects all other callers with `SecurityException`.
 *
 * When a response payload exceeds [SyncProtocolCodec.BINDER_FALLBACK_THRESHOLD_BYTES] (256 KB),
 * starts [SyncSocketServer] and instructs Teleporter Studio to fetch the payload via
 * `adb forward tcp:<ephemeral> localabstract:teleporter_sync`.
 */
class SyncContentProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        enforceShellOrSelfCaller()
        val app = context?.applicationContext as? TeleporterApplication
            ?: return errorBundle("Application container unavailable")
        val container = app.container

        if (method == SyncProtocolCodec.METHOD_START_SOCKET_SERVER) {
            return runCatching {
                val session = container.syncSocketServer.startSession()
                Bundle().apply {
                    putBoolean("ok", true)
                    putString("socketName", session.socketName)
                    putString("sessionToken", session.sessionToken)
                }
            }.getOrElse { errorBundle(it.message ?: "Failed to start sync socket server") }
        }

        val response = runBlocking {
            container.syncRequestHandler.handle(
                SyncSocketRequest(
                    method = method,
                    arg = arg,
                    expectedRevision = extras?.getString(SyncProtocolCodec.EXTRA_EXPECTED_REVISION),
                ),
            )
        }
        if (!response.ok) {
            return errorBundle(response.error ?: "Sync request failed", response.errorCode)
        }

        return when (method) {
            SyncProtocolCodec.METHOD_PING -> Bundle().apply {
                putBoolean("ok", true)
                putInt("protocolVersion", response.protocolVersion ?: SyncProtocolCodec.PROTOCOL_VERSION)
                putLong("companionVersionCode", response.companionVersionCode ?: 1L)
                putBoolean("advancedProtectionEnabled", response.advancedProtectionEnabled ?: false)
            }

            SyncProtocolCodec.METHOD_PULL_CONFIG -> {
                val encoded = response.configBase64.orEmpty()
                if (SyncProtocolCodec.exceedsBinderThreshold(encoded.length)) {
                    socketFallbackBundle(container)
                } else {
                    Bundle().apply {
                        putBoolean("ok", true)
                        putString("configBase64", encoded)
                        putString("configRevision", response.configRevision)
                    }
                }
            }

            SyncProtocolCodec.METHOD_PUSH_CONFIG -> Bundle().apply {
                putBoolean("ok", true)
                putString("appliedUpdatedAt", response.appliedUpdatedAt.orEmpty())
            }

            SyncProtocolCodec.METHOD_GET_INSTALLED_PACKAGES -> {
                val encoded = response.packagesBase64.orEmpty()
                if (SyncProtocolCodec.exceedsBinderThreshold(encoded.length)) {
                    socketFallbackBundle(container)
                } else {
                    Bundle().apply {
                        putBoolean("ok", true)
                        putString("packagesBase64", encoded)
                    }
                }
            }

            else -> errorBundle("Unknown sync method: $method")
        }
    }

    private fun socketFallbackBundle(container: studio.teleporter.companion.AppContainer): Bundle =
        runCatching {
            val session = container.syncSocketServer.startSession()
            Bundle().apply {
                putBoolean("ok", true)
                putBoolean("useSocketFallback", true)
                putString("socketName", session.socketName)
                putString("sessionToken", session.sessionToken)
            }
        }.getOrElse { errorBundle(it.message ?: "Failed to start sync socket fallback") }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        enforceShellOrSelfCaller()
        return null
    }

    override fun getType(uri: Uri): String? {
        enforceShellOrSelfCaller()
        return null
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? {
        enforceShellOrSelfCaller()
        return null
    }

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int {
        enforceShellOrSelfCaller()
        return 0
    }

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int {
        enforceShellOrSelfCaller()
        return 0
    }

    private fun enforceShellOrSelfCaller() {
        val callingUid = Binder.getCallingUid()
        if (!SyncCallerAccess.isAllowed(callingUid = callingUid, myUid = Process.myUid())) {
            throw SecurityException("Teleporter sync access denied for UID $callingUid")
        }
    }

    private fun errorBundle(message: String, code: String? = null): Bundle = Bundle().apply {
        putBoolean("ok", false)
        putString("error", message)
        if (code != null) putString("errorCode", code)
    }
}
