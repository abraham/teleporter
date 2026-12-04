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
import studio.teleporter.companion.data.scanner.AdvancedProtectionStatus

/**
 * Local USB-ADB sync endpoint (`content://studio.teleporter.companion.sync/config`).
 *
 * Strictly restricted to `Process.SHELL_UID` (`uid=2000`, USB ADB) and this app's own UID;
 * every entry point rejects all other callers with `SecurityException`.
 */
class SyncContentProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        enforceShellOrSelfCaller()
        val app = context?.applicationContext as? TeleporterApplication
            ?: return errorBundle("Application container unavailable")
        val container = app.container

        return when (method) {
            SyncProtocolCodec.METHOD_PING -> {
                val versionCode = runCatching {
                    app.packageManager.getPackageInfo(app.packageName, 0).longVersionCode
                }.getOrDefault(1L)
                val aapmEnabled = container.advancedProtectionMonitor.refresh() == AdvancedProtectionStatus.ENABLED
                Bundle().apply {
                    putBoolean("ok", true)
                    putInt("protocolVersion", SyncProtocolCodec.PROTOCOL_VERSION)
                    putLong("companionVersionCode", versionCode)
                    putBoolean("advancedProtectionEnabled", aapmEnabled)
                }
            }

            SyncProtocolCodec.METHOD_PULL_CONFIG -> {
                runCatching {
                    val config = runBlocking {
                        container.repository.seedDefaultsIfEmpty()
                        container.repository.exportSyncConfig()
                    }
                    container.preferences.recordLastMacSync()
                    Bundle().apply {
                        putBoolean("ok", true)
                        putString("configBase64", SyncProtocolCodec.encodeConfig(config))
                    }
                }.getOrElse { errorBundle(it.message ?: "pullConfig failed") }
            }

            SyncProtocolCodec.METHOD_PUSH_CONFIG -> {
                if (arg.isNullOrBlank()) {
                    return errorBundle("Missing base64url config argument")
                }
                runCatching {
                    val config = SyncProtocolCodec.decodeConfig(arg)
                    runBlocking {
                        container.repository.importSyncConfig(config)
                        container.reconcilePendingUpdates()
                        container.notificationManager.refreshAfterPackageChange(
                            container.database.dao().getAvailableUpdates()
                        )
                    }
                    container.preferences.recordLastMacSync()
                    Bundle().apply {
                        putBoolean("ok", true)
                        putString("appliedUpdatedAt", config.updatedAt)
                    }
                }.getOrElse { errorBundle(it.message ?: "pushConfig failed") }
            }

            SyncProtocolCodec.METHOD_GET_INSTALLED_PACKAGES -> {
                runCatching {
                    val apps = runBlocking { container.reconcilePendingUpdates() }
                    Bundle().apply {
                        putBoolean("ok", true)
                        putString("packagesBase64", SyncProtocolCodec.encodeInstalledPackages(apps))
                    }
                }.getOrElse { errorBundle(it.message ?: "getInstalledPackages failed") }
            }

            else -> errorBundle("Unknown sync method: $method")
        }
    }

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

    private fun errorBundle(message: String): Bundle = Bundle().apply {
        putBoolean("ok", false)
        putString("error", message)
    }
}
