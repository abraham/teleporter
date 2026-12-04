package studio.teleporter.companion

import java.io.File
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Test
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.SyncConfig

class FixturesContractTest {
    private val json = Json { ignoreUnknownKeys = false }

    @Test
    fun sampleSyncConfigDecodes() {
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
    }
}
