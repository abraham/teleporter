package studio.teleporter.companion

import androidx.work.NetworkType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.worker.UpdateWorkScheduler

class CompanionModelsTest {
    @Test
    fun fdroidEntityPreservesLocalSyncStateAcrossConfigUpdate() {
        val existing = FDroidRepoEntity(
            id = "fdroid-official",
            name = "F-Droid",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "A".repeat(64),
            enabled = true,
            priority = 0,
            lastTimestamp = 1700086400000L,
            lastSyncedAt = 1700086500000L,
        )
        val updatedConfig = FDroidRepoConfig(
            id = "fdroid-official",
            name = "F-Droid Official",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "a".repeat(64),
            enabled = false,
            priority = 1,
        )

        val merged = FDroidRepoEntity.fromConfig(updatedConfig, existing)
        assertEquals("F-Droid Official", merged.name)
        assertEquals("A".repeat(64), merged.fingerprintSha256)
        assertFalse(merged.enabled)
        assertEquals(1700086400000L, merged.lastTimestamp)
        assertEquals(1700086500000L, merged.lastSyncedAt)
        assertEquals(updatedConfig.copy(fingerprintSha256 = "A".repeat(64)), merged.toConfig())
    }

    @Test
    fun gitEntityPreservesETagAndLatestReleaseAcrossConfigUpdate() {
        val existing = GitReleaseAppEntity(
            id = "gh-app",
            provider = "github",
            displayName = "Fixture App",
            repoUrl = "https://github.com/teleporter-studio/fixture-app",
            owner = "teleporter-studio",
            repo = "fixture-app",
            etag = "\"etag-123\"",
            latestReleaseId = "9001002",
            latestReleaseTag = "v1.1.0",
            lastCheckedAt = 1700090000000L,
        )
        val incoming = GitReleaseAppConfig(
            id = "gh-app",
            provider = GitProviderKind.GITHUB,
            displayName = "Fixture App Renamed",
            repoUrl = "https://github.com/teleporter-studio/fixture-app",
            owner = "teleporter-studio",
            repo = "fixture-app",
            includePrereleases = true,
            pinnedPackageName = "studio.teleporter.fixtureapp",
            pinnedSignerSha256 = "b".repeat(64),
        )

        val merged = GitReleaseAppEntity.fromConfig(incoming, existing)
        assertEquals("\"etag-123\"", merged.etag)
        assertEquals("v1.1.0", merged.latestReleaseTag)
        assertEquals("B".repeat(64), merged.pinnedSignerSha256)
        assertTrue(merged.includePrereleases)
        assertEquals(GitProviderKind.GITHUB, merged.toConfig().provider)
    }

    @Test
    fun workManagerConstraintsRespectWifiOnlyToggle() {
        val unmetered = UpdateWorkScheduler.buildConstraints(wifiOnly = true, requireBatteryNotLow = true)
        assertEquals(NetworkType.UNMETERED, unmetered.requiredNetworkType)
        assertTrue(unmetered.requiresBatteryNotLow())

        val connected = UpdateWorkScheduler.buildConstraints(wifiOnly = false, requireBatteryNotLow = false)
        assertEquals(NetworkType.CONNECTED, connected.requiredNetworkType)
        assertFalse(connected.requiresBatteryNotLow())
    }
}
