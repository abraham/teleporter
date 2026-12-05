package studio.teleporter.companion.sync

import kotlinx.coroutines.CancellationException
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.data.scanner.InstalledAppInfo

/**
 * Pure suspend sync RPC dispatcher shared by `SyncContentProvider` (Binder) and `SyncSocketServer`
 * (`adb forward` fallback for payloads exceeding 256 KB). Blocking bridges (`runBlocking`) live
 * solely at the synchronous transport edges.
 */
class SyncRequestHandler(
    private val repository: CompanionRepository,
    private val readCompanionVersionCode: () -> Long,
    private val isAdvancedProtectionEnabled: () -> Boolean,
    private val reconcileAndRefreshInstalledApps: suspend () -> List<InstalledAppInfo>,
    private val refreshFDroidMatchedSources: suspend () -> Unit = {},
    private val refreshNotifications: (List<AvailableUpdateEntity>) -> Unit,
    private val recordLastMacSync: () -> Unit,
) {
    suspend fun handle(request: SyncSocketRequest): SyncSocketResponse = when (request.method) {
        SyncProtocolCodec.METHOD_PING -> {
            SyncSocketResponse(
                ok = true,
                protocolVersion = SyncProtocolCodec.PROTOCOL_VERSION,
                companionVersionCode = readCompanionVersionCode(),
                advancedProtectionEnabled = isAdvancedProtectionEnabled(),
            )
        }

        SyncProtocolCodec.METHOD_PULL_CONFIG -> {
            try {
                repository.seedDefaultsIfEmpty()
                val config = repository.exportSyncConfig()
                recordLastMacSync()
                SyncSocketResponse(
                    ok = true,
                    configBase64 = SyncProtocolCodec.encodeConfig(config),
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                SyncSocketResponse(ok = false, error = e.message ?: "pullConfig failed")
            }
        }

        SyncProtocolCodec.METHOD_PUSH_CONFIG -> {
            val arg = request.arg
            if (arg.isNullOrBlank()) {
                SyncSocketResponse(ok = false, error = "Missing base64url config argument")
            } else {
                try {
                    val config = SyncProtocolCodec.decodeConfig(arg)
                    repository.importSyncConfig(config)
                    reconcileAndRefreshInstalledApps()
                    refreshFDroidMatchedSources()
                    refreshNotifications(repository.getAvailableUpdates())
                    recordLastMacSync()
                    SyncSocketResponse(
                        ok = true,
                        appliedUpdatedAt = config.updatedAt,
                    )
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    SyncSocketResponse(ok = false, error = e.message ?: "pushConfig failed")
                }
            }
        }

        SyncProtocolCodec.METHOD_GET_INSTALLED_PACKAGES -> {
            try {
                val apps = reconcileAndRefreshInstalledApps()
                SyncSocketResponse(
                    ok = true,
                    packagesBase64 = SyncProtocolCodec.encodeInstalledPackages(apps),
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                SyncSocketResponse(ok = false, error = e.message ?: "getInstalledPackages failed")
            }
        }

        else -> SyncSocketResponse(ok = false, error = "Unknown sync method: ${request.method}")
    }
}
