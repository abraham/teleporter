package studio.teleporter.companion

import androidx.work.NetworkType
import androidx.work.WorkInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.ui.UpdateCheckStatus
import studio.teleporter.companion.worker.UpdateWorkScheduler

class CompanionModelsTest {
    @Test
    fun fdroidEntityRoundTripsDomainModelAndNormalizesFingerprint() {
        val domain = FDroidRepo(
            id = "fdroid-official",
            name = "F-Droid Official",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "a".repeat(64),
            enabled = false,
            priority = 1,
            lastTimestamp = 1700086400000L,
            lastSyncedAt = 1700086500000L,
        )

        val entity = FDroidRepoEntity.fromDomain(domain)
        assertEquals("F-Droid Official", entity.name)
        assertEquals("A".repeat(64), entity.fingerprintSha256)
        assertFalse(entity.enabled)
        assertEquals(1700086400000L, entity.lastTimestamp)
        assertEquals(1700086500000L, entity.lastSyncedAt)
        assertEquals(domain.copy(fingerprintSha256 = "A".repeat(64)), entity.toDomain())
    }

    @Test
    fun gitEntityRoundTripsDomainModelAndNormalizesSigner() {
        val domain = GitReleaseApp(
            id = "gh-app",
            provider = GitProvider.GITHUB,
            displayName = "Fixture App",
            repoUrl = "https://github.com/teleporter-studio/fixture-app",
            owner = "teleporter-studio",
            repo = "fixture-app",
            includePrereleases = true,
            pinnedPackageName = "studio.teleporter.fixtureapp",
            pinnedSignerSha256 = "b".repeat(64),
            etag = "\"etag-123\"",
            latestReleaseId = "9001002",
            latestReleaseTag = "v1.1.0",
            lastCheckedAt = 1700090000000L,
        )

        val entity = GitReleaseAppEntity.fromDomain(domain)
        assertEquals("\"etag-123\"", entity.etag)
        assertEquals("v1.1.0", entity.latestReleaseTag)
        assertEquals("B".repeat(64), entity.pinnedSignerSha256)
        assertTrue(entity.includePrereleases)
        assertEquals(domain.copy(pinnedSignerSha256 = "B".repeat(64)), entity.toDomain())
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

    @Test
    fun workStateMapperCoversIdleQueuedRunningPeriodicAndFailedStates() {
        assertEquals(
            UpdateCheckStatus.Idle,
            UpdateWorkScheduler.mapWorkStates(emptyList(), listOf(WorkInfo.State.ENQUEUED)),
        )
        assertEquals(
            UpdateCheckStatus.Queued,
            UpdateWorkScheduler.mapWorkStates(listOf(WorkInfo.State.ENQUEUED), emptyList()),
        )
        assertEquals(
            UpdateCheckStatus.Queued,
            UpdateWorkScheduler.mapWorkStates(listOf(WorkInfo.State.BLOCKED), emptyList()),
        )
        assertEquals(
            UpdateCheckStatus.Running,
            UpdateWorkScheduler.mapWorkStates(listOf(WorkInfo.State.RUNNING), emptyList()),
        )
        assertEquals(
            UpdateCheckStatus.Running,
            UpdateWorkScheduler.mapWorkStates(emptyList(), listOf(WorkInfo.State.RUNNING)),
        )
        assertTrue(
            UpdateWorkScheduler.mapWorkStates(listOf(WorkInfo.State.FAILED), emptyList()) is UpdateCheckStatus.Failed
        )
        assertTrue(
            UpdateWorkScheduler.mapWorkStates(listOf(WorkInfo.State.CANCELLED), emptyList()) is UpdateCheckStatus.Failed
        )
    }
}
