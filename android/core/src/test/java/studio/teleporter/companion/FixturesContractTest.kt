package studio.teleporter.companion

import java.io.File
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.sync.SyncConfig

class FixturesContractTest {
    private val json = Json { ignoreUnknownKeys = false }

    @Test
    fun sampleSyncConfigDecodesAndMapsCleanlyToDomainModels() {
        val sampleFile = File("../../shared/fixtures/sync-config.sample.json")
        val config = json.decodeFromString(SyncConfig.serializer(), sampleFile.readText())

        assertEquals(1, config.schemaVersion)
        assertEquals(1, config.fdroidRepos.size)
        assertEquals("fdroid-official", config.fdroidRepos.first().id)
        assertEquals(1, config.gitReleaseApps.size)
        assertEquals(GitProviderKind.GITHUB, config.gitReleaseApps.first().provider)
        assertEquals("studio.teleporter.fixtureapp", config.gitReleaseApps.first().pinnedPackageName)
        assertEquals(listOf("com.example.ignored"), config.ignoredPackages)
        assertEquals("gh-fixture-app", config.pinnedPackageSources["studio.teleporter.fixtureapp"])

        // Verify Sync DTO <-> Domain mappers preserve local sync cache fields.
        val existingRepo = FDroidRepo(
            id = "fdroid-official",
            name = "F-Droid",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "A".repeat(64),
            lastTimestamp = 1700086400000L,
            lastSyncedAt = 1700086500000L,
        )
        val mergedRepo = FDroidRepoConfig(
            id = "fdroid-official",
            name = "F-Droid Official",
            url = "https://f-droid.org/repo",
            fingerprintSha256 = "a".repeat(64),
            enabled = false,
            priority = 1,
        ).toDomain(existingRepo)
        assertEquals("A".repeat(64), mergedRepo.fingerprintSha256)
        assertFalse(mergedRepo.enabled)
        assertEquals(1700086400000L, mergedRepo.lastTimestamp)
        assertEquals(1700086500000L, mergedRepo.lastSyncedAt)
        assertEquals("F-Droid Official", FDroidRepoConfig.fromDomain(mergedRepo).name)

        val existingGit = GitReleaseApp(
            id = "gh-app",
            provider = GitProvider.GITHUB,
            displayName = "Fixture App",
            repoUrl = "https://github.com/teleporter-studio/fixture-app",
            owner = "teleporter-studio",
            repo = "fixture-app",
            etag = "\"etag-123\"",
            latestReleaseId = "9001002",
            latestReleaseTag = "v1.1.0",
            lastCheckedAt = 1700090000000L,
        )
        val mergedGit = GitReleaseAppConfig(
            id = "gh-app",
            provider = GitProviderKind.GITHUB,
            displayName = "Fixture App Renamed",
            repoUrl = "https://github.com/teleporter-studio/fixture-app",
            owner = "teleporter-studio",
            repo = "fixture-app",
            includePrereleases = true,
            pinnedPackageName = "studio.teleporter.fixtureapp",
            pinnedSignerSha256 = "b".repeat(64),
        ).toDomain(existingGit)
        assertEquals("\"etag-123\"", mergedGit.etag)
        assertEquals("v1.1.0", mergedGit.latestReleaseTag)
        assertEquals("B".repeat(64), mergedGit.pinnedSignerSha256)
        assertTrue(mergedGit.includePrereleases)
        assertEquals(GitProviderKind.GITHUB, GitReleaseAppConfig.fromDomain(mergedGit).provider)
    }
}
