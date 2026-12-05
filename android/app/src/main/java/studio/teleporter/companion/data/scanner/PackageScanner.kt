package studio.teleporter.companion.data.scanner

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import studio.teleporter.companion.domain.crypto.SigningCertExtractor
import studio.teleporter.companion.domain.model.InstalledApp

class PackageScanner(context: Context) {
    private val packageManager: PackageManager = context.applicationContext.packageManager

    fun scanInstalledApps(includeUpdatedSystemApps: Boolean = true): List<InstalledApp> {
        val packages = getInstalledPackagesWithSignatures()
        return packages
            .mapNotNull { info ->
                val appInfo = info.applicationInfo ?: return@mapNotNull null
                val isSystem = (appInfo.flags and ApplicationInfo.FLAG_SYSTEM) != 0
                val isUpdatedSystem = (appInfo.flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
                if (!shouldInclude(isSystem, isUpdatedSystem, includeUpdatedSystemApps)) {
                    return@mapNotNull null
                }
                toInstalledApp(info, appInfo, isSystem, isUpdatedSystem)
            }
            .sortedWith(
                compareByDescending<InstalledApp> { it.isADBSideloaded }
                    .thenBy(String.CASE_INSENSITIVE_ORDER) { it.appName }
            )
    }

    fun inspectPackage(packageName: String): InstalledApp? {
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
        return toInstalledApp(info, appInfo, isSystem, isUpdatedSystem)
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

    private fun toInstalledApp(
        info: PackageInfo,
        appInfo: ApplicationInfo,
        isSystem: Boolean,
        isUpdatedSystem: Boolean,
    ): InstalledApp {
        val label = runCatching { packageManager.getApplicationLabel(appInfo).toString() }
            .getOrDefault(info.packageName)
            .ifBlank { info.packageName }

        val (installer, initiator) = readInstallSource(info.packageName)
        val (signers, pastSigners) = extractSignatures(info)

        return InstalledApp(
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
