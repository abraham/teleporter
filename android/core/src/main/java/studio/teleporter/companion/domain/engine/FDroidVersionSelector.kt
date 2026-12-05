package studio.teleporter.companion.domain.engine

import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.fdroid.FDroidPackageVersion

object FDroidVersionSelector {
    fun selectBestCompatibleVersion(
        versions: List<FDroidPackageVersion>,
        deviceSdk: Int,
        supportedAbis: List<String>,
        installed: InstalledApp,
    ): FDroidPackageVersion? {
        val abiPriority = supportedAbis.mapIndexed { idx, abi -> abi.lowercase() to idx }.toMap()

        return versions
            .mapNotNull { v ->
                if (v.minSdkVersion != null && v.minSdkVersion > deviceSdk) return@mapNotNull null
                if (v.maxSdkVersion != null && v.maxSdkVersion < deviceSdk) return@mapNotNull null

                val abiRank = if (v.nativeCode.isEmpty()) {
                    Int.MAX_VALUE
                } else {
                    v.nativeCode.mapNotNull { abiPriority[it.lowercase()] }.minOrNull()
                        ?: return@mapNotNull null
                }

                if (installed.signerSha256s.isNotEmpty() && v.signerSha256s.isNotEmpty()) {
                    if (v.signerSha256s.none { installed.matchesSigner(it) }) return@mapNotNull null
                }

                v to abiRank
            }
            .sortedWith(
                compareByDescending<Pair<FDroidPackageVersion, Int>> { it.first.versionCode }
                    .thenBy { it.second }
                    .thenBy { it.first.sha256 }
            )
            .firstOrNull()
            ?.first
    }
}
