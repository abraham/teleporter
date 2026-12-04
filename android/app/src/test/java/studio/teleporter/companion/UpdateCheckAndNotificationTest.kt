package studio.teleporter.companion

import java.io.ByteArrayInputStream
import java.io.File
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.db.NotificationHistory
import studio.teleporter.companion.data.fdroid.FDroidHttpClient
import studio.teleporter.companion.data.fdroid.FDroidHttpResponse
import studio.teleporter.companion.data.fdroid.FDroidRepoChecker
import studio.teleporter.companion.data.gitreleases.GitHttpClient
import studio.teleporter.companion.data.gitreleases.GitHttpResponse
import studio.teleporter.companion.data.gitreleases.GitReleaseChecker
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.notifications.NotificationDecision
import studio.teleporter.companion.notifications.NotificationDeduplicator
import studio.teleporter.companion.worker.UpdateCheckEngine

class UpdateCheckAndNotificationTest {
    private val fixturesDir = File("../../shared/fixtures")
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun notificationDeduplicatorSuppressesDuplicatesReAlertsOnNewUpdateAndCancelsWhenEmpty() {
        val u1 = AvailableUpdateEntity(
            packageName = "org.a", appName = "App A", sourceId = "fdroid", sourceLabel = "F-Droid",
            installedVersionName = "1.0", installedVersionCode = 1,
            availableVersionLabel = "2.0", availableVersionCode = 2, detectedAt = 1000L,
        )
        val u2 = AvailableUpdateEntity(
            packageName = "org.b", appName = "App B", sourceId = "gh", sourceLabel = "GitHub",
            installedVersionName = "1.0", installedVersionCode = 1,
            availableVersionLabel = "v1.1", availableVersionCode = null, detectedAt = 1000L,
        )

        val day0 = 1_700_000_000_000L

        // 1. First detection -> Post single-app formatted notification
        val d1 = NotificationDeduplicator.decide(listOf(u1), NotificationHistory(), day0, weeklyReminderEnabled = true)
        assertTrue(d1 is NotificationDecision.Post)
        val p1 = d1 as NotificationDecision.Post
        assertEquals("Update available for App A", p1.content.title)

        // 2. Same updates 1 day later -> SuppressDuplicate
        val history1 = NotificationHistory(p1.digest, day0)
        val d2 = NotificationDeduplicator.decide(listOf(u1), history1, day0 + TimeUnit.DAYS.toMillis(1), weeklyReminderEnabled = true)
        assertEquals(NotificationDecision.SuppressDuplicate, d2)

        // 3. Same updates 8 days later with weekly reminder on -> Post reminder
        val d3 = NotificationDeduplicator.decide(listOf(u1), history1, day0 + TimeUnit.DAYS.toMillis(8), weeklyReminderEnabled = true)
        assertTrue(d3 is NotificationDecision.Post)

        // 4. Same updates 8 days later with weekly reminder OFF -> SuppressDuplicate
        val d4 = NotificationDeduplicator.decide(listOf(u1), history1, day0 + TimeUnit.DAYS.toMillis(8), weeklyReminderEnabled = false)
        assertEquals(NotificationDecision.SuppressDuplicate, d4)

        // 5. New update arrives -> Post grouped notification
        val d5 = NotificationDeduplicator.decide(listOf(u1, u2), history1, day0 + TimeUnit.HOURS.toMillis(2), weeklyReminderEnabled = true)
        assertTrue(d5 is NotificationDecision.Post)
        val p5 = d5 as NotificationDecision.Post
        assertEquals("2 app updates available", p5.content.title)
        assertEquals(2, p5.content.inboxLines.size)
        assertNull(p5.content.summaryText)

        // 6. 7 updates -> truncates to 5 InboxStyle lines + "+ 2 more"
        val seven = (1..7).map { i -> u1.copy(packageName = "org.app$i", appName = "App $i") }
        val formatted7 = NotificationDeduplicator.formatContent(seven)
        assertEquals("7 app updates available", formatted7.title)
        assertEquals(5, formatted7.inboxLines.size)
        assertEquals("+ 2 more", formatted7.summaryText)

        // 7. Empty list -> Cancel
        assertEquals(NotificationDecision.Cancel, NotificationDeduplicator.decide(emptyList(), history1, day0, true))
    }

    @Test
    fun updateCheckEngineCombinesFDroidAndGitHubFixturesAndIsolatesFailingSources() = runBlocking {
        val manifest = json.parseToJsonElement(File(fixturesDir, "fixtures-manifest.json").readText()).jsonObject
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val signerA = manifest["signerASha256"]!!.jsonPrimitive.content
        val pkgName = manifest["packageName"]!!.jsonPrimitive.content

        val fdroidBase = "https://fixtures.teleporter.studio/fdroid/repo"
        val fdroidClient = object : FDroidHttpClient {
            override suspend fun get(url: String): FDroidHttpResponse = when (url) {
                "$fdroidBase/entry.jar" -> FDroidHttpResponse(200, ByteArrayInputStream(File(fixturesDir, "fdroid/entry.jar").readBytes()))
                "$fdroidBase/index-v2.json" -> FDroidHttpResponse(200, ByteArrayInputStream(File(fixturesDir, "fdroid/index-v2.json").readBytes()))
                else -> FDroidHttpResponse(500, ByteArrayInputStream(ByteArray(0)))
            }
        }
        val gitClient = object : GitHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse =
                if (url.contains("ok-repo")) {
                    GitHttpResponse(200, mapOf("ETag" to "\"ok\""), File(fixturesDir, "github/latest-release.json").readText())
                } else {
                    GitHttpResponse(500)
                }
        }

        val engine = UpdateCheckEngine(
            fdroidChecker = FDroidRepoChecker(fdroidClient),
            gitChecker = GitReleaseChecker(gitClient),
        )

        val installed = listOf(
            InstalledAppInfo(
                packageName = pkgName, appName = "Fixture App", versionCode = 1, versionName = "1.0.0",
                signerSha256s = listOf(signerA),
            ),
            InstalledAppInfo(
                packageName = "org.git.app", appName = "Git App", versionCode = 1, versionName = "1.0.0",
                signerSha256s = listOf(signerA),
            ),
        )
        val fdroidRepos = listOf(
            FDroidRepoEntity(id = "fx", name = "Fixture F-Droid", url = fdroidBase, fingerprintSha256 = repoFp),
            FDroidRepoEntity(id = "broken", name = "Broken Repo", url = "https://broken.example/repo", fingerprintSha256 = repoFp),
        )
        val gitApps = listOf(
            GitReleaseAppEntity(
                id = "gh-ok", provider = "github", displayName = "Git App",
                repoUrl = "https://github.com/o/ok-repo", owner = "o", repo = "ok-repo",
                pinnedPackageName = "org.git.app", pinnedSignerSha256 = signerA,
                lastInstalledTag = "v1.0.0", lastInstalledReleaseId = "9001001",
            ),
        )

        val result = engine.runCheck(
            installedApps = installed,
            deviceSdk = 37,
            supportedAbis = listOf("arm64-v8a"),
            fdroidRepos = fdroidRepos,
            gitApps = gitApps,
            ignoredPackages = emptySet(),
            pinnedSources = emptyMap(),
            nowEpochMillis = 1_700_100_000_000L,
        )

        assertEquals(3, result.sourcesAttempted)
        assertEquals(1, result.sourcesFailed) // Broken Repo failed without blocking the other 2!
        assertEquals(2, result.availableUpdates.size)
        assertEquals(listOf(pkgName, "org.git.app"), result.availableUpdates.map { it.packageName })
        assertEquals(2L, result.availableUpdates[0].availableVersionCode)
        assertEquals("v1.1.0", result.availableUpdates[1].availableVersionLabel)
    }
}
