package studio.teleporter.companion.sync

import java.nio.charset.StandardCharsets
import java.util.Base64
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import studio.teleporter.companion.domain.model.InstalledApp

object SyncCallerAccess {
    const val SHELL_UID = 2000

    fun isAllowed(callingUid: Int, myUid: Int): Boolean =
        callingUid == SHELL_UID || callingUid == myUid
}

object SyncProtocolCodec {
    const val AUTHORITY = "studio.teleporter.companion.sync"
    const val PROTOCOL_VERSION = 1
    const val SOCKET_NAME = "teleporter_sync"
    const val BINDER_FALLBACK_THRESHOLD_BYTES = 256 * 1024
    const val MAX_SOCKET_FRAME_BYTES = 32 * 1024 * 1024

    const val METHOD_PING = "ping"
    const val METHOD_PULL_CONFIG = "pullConfig"
    const val METHOD_PUSH_CONFIG = "pushConfig"
    const val METHOD_GET_INSTALLED_PACKAGES = "getInstalledPackages"
    const val METHOD_START_SOCKET_SERVER = "startSocketServer"

    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    fun exceedsBinderThreshold(byteLength: Int): Boolean =
        byteLength > BINDER_FALLBACK_THRESHOLD_BYTES

    fun encodeBase64Url(text: String): String =
        Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(text.toByteArray(StandardCharsets.UTF_8))

    fun decodeBase64Url(encoded: String): String =
        String(Base64.getUrlDecoder().decode(encoded.trim()), StandardCharsets.UTF_8)

    fun encodeConfig(config: SyncConfig): String =
        encodeBase64Url(json.encodeToString(SyncConfig.serializer(), config))

    fun decodeConfig(base64Url: String): SyncConfig {
        val rawJson = decodeBase64Url(base64Url)
        val parsed = json.decodeFromString(SyncConfig.serializer(), rawJson)
        require(parsed.schemaVersion == 1) { "Unsupported schemaVersion: ${parsed.schemaVersion}" }
        return parsed
    }

    fun encodeInstalledPackages(packages: List<InstalledApp>): String =
        encodeBase64Url(json.encodeToString(packages.map(InstalledPackageDto::fromDomain)))

    fun decodeInstalledPackages(base64Url: String): List<InstalledApp> =
        json.decodeFromString<List<InstalledPackageDto>>(decodeBase64Url(base64Url))
            .map(InstalledPackageDto::toDomain)
}
