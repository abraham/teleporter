package studio.teleporter.companion.sync

import java.nio.charset.StandardCharsets
import java.util.Base64
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import studio.teleporter.companion.data.scanner.InstalledAppInfo

object SyncCallerAccess {
    const val SHELL_UID = 2000

    fun isAllowed(callingUid: Int, myUid: Int): Boolean =
        callingUid == SHELL_UID || callingUid == myUid
}

object SyncProtocolCodec {
    const val AUTHORITY = "studio.teleporter.companion.sync"
    const val PROTOCOL_VERSION = 1

    const val METHOD_PING = "ping"
    const val METHOD_PULL_CONFIG = "pullConfig"
    const val METHOD_PUSH_CONFIG = "pushConfig"
    const val METHOD_GET_INSTALLED_PACKAGES = "getInstalledPackages"

    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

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

    fun encodeInstalledPackages(packages: List<InstalledAppInfo>): String =
        encodeBase64Url(json.encodeToString(packages))

    fun decodeInstalledPackages(base64Url: String): List<InstalledAppInfo> =
        json.decodeFromString(decodeBase64Url(base64Url))
}
