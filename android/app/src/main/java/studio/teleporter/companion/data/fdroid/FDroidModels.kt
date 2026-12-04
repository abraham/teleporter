package studio.teleporter.companion.data.fdroid

import kotlinx.serialization.Serializable

enum class FDroidIndexFormat {
    V2,
    V1,
}

@Serializable
data class FDroidIndexFile(
    val name: String,
    val sha256: String,
    val size: Long? = null,
    val numPackages: Int? = null,
)

@Serializable
data class FDroidEntry(
    val timestamp: Long,
    val version: Int,
    val maxAge: Int? = null,
    val index: FDroidIndexFile,
    val diffs: Map<String, FDroidIndexFile>? = null,
)

data class FDroidPackageVersion(
    val packageName: String,
    val versionCode: Long,
    val versionName: String,
    val apkPath: String,
    val sha256: String,
    val size: Long,
    val minSdkVersion: Int? = null,
    val targetSdkVersion: Int? = null,
    val maxSdkVersion: Int? = null,
    val signerSha256s: List<String> = emptyList(),
    val nativeCode: List<String> = emptyList(),
    val whatsNew: String? = null,
)

data class FDroidMonitoredApp(
    val packageName: String,
    val name: String,
    val summary: String,
    val versions: List<FDroidPackageVersion>,
)

data class FDroidFilteredIndex(
    val format: FDroidIndexFormat,
    val timestamp: Long,
    val repoName: String,
    val apps: Map<String, FDroidMonitoredApp>,
)

object FDroidLocalization {
    fun resolve(map: Map<String, String>?, fallback: String = ""): String {
        if (map.isNullOrEmpty()) return fallback
        for (locale in listOf("en-US", "en")) {
            val v = map[locale]
            if (!v.isNullOrEmpty()) return v
        }
        return map.keys.sorted().firstOrNull()?.let { map[it] } ?: fallback
    }
}
