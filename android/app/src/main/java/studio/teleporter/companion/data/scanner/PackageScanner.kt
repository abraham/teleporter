package studio.teleporter.companion.data.scanner

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import java.security.MessageDigest
import kotlinx.serialization.Serializable

@Serializable
data class InstalledAppInfo(
    val packageName: String,
    val appName: String,
    val versionCode: Long,
    val versionName: String,
    val installerPackageName: String? = null,
    val initiatingPackageName: String? = null,
    val signerSha256s: List<String> = emptyList(),
    val pastSignerSha256s: List<String> = emptyList(),
    val isSystemApp: Boolean = false,
    val isUpdatedSystemApp: Boolean = false,
    val isDisabled: Boolean = false,
) {
    val isADBSideloaded: Boolean
        get() = initiatingPackageName == SHELL_PACKAGE

    fun matchesSigner(expectedSha256: String): Boolean {
        val normalized = SigningCertExtractor.normalizeFingerprint(expectedSha256)
        if (normalized.isEmpty()) return false
        return signerSha256s.any { it.equals(normalized, ignoreCase = true) } ||
            pastSignerSha256s.any { it.equals(normalized, ignoreCase = true) }
    }

    companion object {
        const val SHELL_PACKAGE = "com.android.shell"
    }
}

object SigningCertExtractor {
    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return buildString(digest.size * 2) {
            for (b in digest) {
                append(String.format("%02X", b))
            }
        }
    }

    fun normalizeFingerprint(raw: String): String =
        raw.replace(":", "").replace(" ", "").trim().uppercase()

    /**
     * Computes uppercase 64-char SHA-256 digests for current leaf signers and rotated past signers
     * (deduplicated, with current signers excluded from the past-signers list).
     */
    fun extractSha256Digests(
        currentCertBytes: List<ByteArray>,
        historyCertBytes: List<ByteArray> = emptyList(),
    ): Pair<List<String>, List<String>> {
        val current = currentCertBytes.map(::sha256Hex).distinct()
        val currentSet = current.toSet()
        val past = historyCertBytes
            .map(::sha256Hex)
            .distinct()
            .filter { it !in currentSet }
        return current to past
    }
}

class PackageScanner(context: Context) {
    private val packageManager: PackageManager = context.applicationContext.packageManager

    fun scanInstalledApps(includeUpdatedSystemApps: Boolean = false): List<InstalledAppInfo> {
        val packages = getInstalledPackagesWithSignatures()
        return packages
            .mapNotNull { info ->
                val appInfo = info.applicationInfo ?: return@mapNotNull null
                val isSystem = (appInfo.flags and ApplicationInfo.FLAG_SYSTEM) != 0
                val isUpdatedSystem = (appInfo.flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
                if (!shouldInclude(isSystem, isUpdatedSystem, includeUpdatedSystemApps)) {
                    return@mapNotNull null
                }
                toInstalledAppInfo(info, appInfo, isSystem, isUpdatedSystem)
            }
            .sortedWith(
                compareByDescending<InstalledAppInfo> { it.isADBSideloaded }
                    .thenBy(String.CASE_INSENSITIVE_ORDER) { it.appName }
            )
    }

    fun inspectPackage(packageName: String): InstalledAppInfo? {
        val info = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            }
        } catch (_: PackageManager.NameNotFoundException) {
            return null
        }

        val appInfo = info.applicationInfo ?: return null
        val isSystem = (appInfo.flags and ApplicationInfo.FLAG_SYSTEM) != 0
        val isUpdatedSystem = (appInfo.flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
        return toInstalledAppInfo(info, appInfo, isSystem, isUpdatedSystem)
    }

    private fun getInstalledPackagesWithSignatures(): List<PackageInfo> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getInstalledPackages(
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong())
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.getInstalledPackages(PackageManager.GET_SIGNING_CERTIFICATES)
        }

    private fun toInstalledAppInfo(
        info: PackageInfo,
        appInfo: ApplicationInfo,
        isSystem: Boolean,
        isUpdatedSystem: Boolean,
    ): InstalledAppInfo {
        val label = runCatching { packageManager.getApplicationLabel(appInfo).toString() }
            .getOrDefault(info.packageName)
            .ifBlank { info.packageName }

        val (installer, initiator) = readInstallSource(info.packageName)
        val (signers, pastSigners) = extractSignatures(info)

        return InstalledAppInfo(
            packageName = info.packageName,
            appName = label,
            versionCode = info.longVersionCode,
            versionName = info.versionName.orEmpty(),
            installerPackageName = installer,
            initiatingPackageName = initiator,
            signerSha256s = signers,
            pastSignerSha256s = pastSigners,
            isSystemApp = isSystem,
            isUpdatedSystemApp = isUpdatedSystem,
            isDisabled = !appInfo.enabled,
        )
    }

    private fun readInstallSource(packageName: String): Pair<String?, String?> {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val sourceInfo = packageManager.getInstallSourceInfo(packageName)
                sourceInfo.installingPackageName to sourceInfo.initiatingPackageName
            } else {
                @Suppress("DEPRECATION")
                val installer = packageManager.getInstallerPackageName(packageName)
                installer to null
            }
        } catch (_: Exception) {
            null to null
        }
    }

    private fun extractSignatures(info: PackageInfo): Pair<List<String>, List<String>> {
        val signingInfo = info.signingInfo ?: return emptyList<String>() to emptyList()
        val currentBytes = signingInfo.apkContentsSigners?.map { it.toByteArray() }.orEmpty()
        val historyBytes = if (!signingInfo.hasMultipleSigners()) {
            signingInfo.signingCertificateHistory?.map { it.toByteArray() }.orEmpty()
        } else {
            emptyList()
        }
        return SigningCertExtractor.extractSha256Digests(
            currentCertBytes = currentBytes,
            historyCertBytes = historyBytes,
        )
    }

    companion object {
        fun shouldInclude(
            isSystemApp: Boolean,
            isUpdatedSystemApp: Boolean,
            includeUpdatedSystemApps: Boolean,
        ): Boolean {
            if (!isSystemApp) return true
            return includeUpdatedSystemApps && isUpdatedSystemApp
        }
    }
}
