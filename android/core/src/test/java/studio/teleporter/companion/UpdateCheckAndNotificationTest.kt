package studio.teleporter.companion

import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.domain.engine.FDroidSourceMatcher
import studio.teleporter.companion.domain.engine.NotificationDecision
import studio.teleporter.companion.domain.engine.NotificationDeduplicator
import studio.teleporter.companion.domain.engine.UpdateCheckEngine
import studio.teleporter.companion.domain.model.AvailableUpdate
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.model.NotificationHistory
import studio.teleporter.companion.fdroid.FDroidHttpClient
import studio.teleporter.companion.fdroid.FDroidRepoChecker
import studio.teleporter.companion.fdroid.FileFDroidSnapshotStore
import studio.teleporter.companion.gitreleases.GitHttpClient
import studio.teleporter.companion.gitreleases.GitHttpResponse
import studio.teleporter.companion.gitreleases.GitReleaseChecker

class UpdateCheckAndNotificationTest {
    private val fixturesDir = File("../../shared/fixtures")
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun notificationDeduplicatorSuppressesDuplicatesReAlertsOnNewUpdateAndCancelsWhenEmpty() {
        val u1 = AvailableUpdate(
            packageName = "org.a", appName = "App A", sourceId = "fdroid", sourceLabel = "F-Droid",
            installedVersionName = "1.0", installedVersionCode = 1,
            availableVersionLabel = "2.0", availableVersionCode = 2, detectedAt = 1000L,
        )
        val u2 = AvailableUpdate(
            packageName = "org.b", appName = "App B", sourceId = "gh", sourceLabel = "GitHub",
            installedVersionName = "1.0", installedVersionCode = 1,
            availableVersionLabel = "v1.1", availableVersionCode = null, detectedAt = 1000L,
        )

        val day0 = 1_700_000_000_000L

        val d1 = NotificationDeduplicator.decide(listOf(u1), NotificationHistory(), day0, weeklyReminderEnabled = true)
        assertTrue(d1 is NotificationDecision.Post)
        val p1 = d1 as NotificationDecision.Post
        assertEquals("Update available for App A", p1.content.title)

        val history1 = NotificationHistory(p1.digest, day0)
        val d2 = NotificationDeduplicator.decide(listOf(u1), history1, day0 + TimeUnit.DAYS.toMillis(1), weeklyReminderEnabled = true)
        assertEquals(NotificationDecision.SuppressDuplicate, d2)

        val d3 = NotificationDeduplicator.decide(listOf(u1), history1, day0 + TimeUnit.DAYS.toMillis(8), weeklyReminderEnabled = true)
        assertTrue(d3 is NotificationDecision.Post)

        val d4 = NotificationDeduplicator.decide(listOf(u1), history1, day0 + TimeUnit.DAYS.toMillis(8), weeklyReminderEnabled = false)
        assertEquals(NotificationDecision.SuppressDuplicate, d4)

        val d5 = NotificationDeduplicator.decide(listOf(u1, u2), history1, day0 + TimeUnit.HOURS.toMillis(2), weeklyReminderEnabled = true)
        assertTrue(d5 is NotificationDecision.Post)
        val p5 = d5 as NotificationDecision.Post
        assertEquals("2 app updates available", p5.content.title)
        assertEquals(2, p5.content.inboxLines.size)
        assertEquals("App B 1.0 → 1.1", p5.content.inboxLines[1])
        assertNull(p5.content.summaryText)

        val single = NotificationDeduplicator.formatContent(listOf(u2.copy(installedVersionName = "0.3.0", availableVersionLabel = "v0.4.0")))
        assertEquals("App B 0.3.0 → 0.4.0", single.inboxLines.single())
        assertTrue(single.text.startsWith("0.3.0 → 0.4.0 • "))
        assertEquals("version-2 → 2.0-rc1", u1.copy(installedVersionName = "version-2", availableVersionLabel = "V2.0-rc1").versionChangeLabel)

        val seven = (1..7).map { i -> u1.copy(packageName = "org.app$i", appName = "App $i") }
        val formatted7 = NotificationDeduplicator.formatContent(seven)
        assertEquals("7 app updates available", formatted7.title)
        assertEquals(5, formatted7.inboxLines.size)
        assertEquals("+ 2 more", formatted7.summaryText)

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
            override suspend fun <T> getStream(
                url: String,
                consumer: (statusCode: Int, bodyStream: InputStream) -> T,
            ): T {
                val (status, bytes) = when (url) {
                    "$fdroidBase/entry.jar" -> 200 to File(fixturesDir, "fdroid/entry.jar").readBytes()
                    "$fdroidBase/index-v2.json" -> 200 to File(fixturesDir, "fdroid/index-v2.json").readBytes()
                    else -> 500 to ByteArray(0)
                }
                return ByteArrayInputStream(bytes).use { consumer(status, it) }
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
            InstalledApp(
                packageName = pkgName, appName = "Fixture App", versionCode = 1, versionName = "1.0.0",
                signerSha256s = listOf(signerA),
            ),
            InstalledApp(
                packageName = "org.git.app", appName = "Git App", versionCode = 1, versionName = "1.0.0",
                signerSha256s = listOf(signerA),
            ),
            InstalledApp(
                packageName = "org.disabled.app", appName = "Disabled App", versionCode = 1, versionName = "1.0.0",
                signerSha256s = listOf(signerA),
                isDisabled = true,
            ),
        )
        val fdroidRepos = listOf(
            FDroidRepo(id = "fx", name = "Fixture F-Droid", url = fdroidBase, fingerprintSha256 = repoFp),
            FDroidRepo(id = "broken", name = "Broken Repo", url = "https://broken.example/repo", fingerprintSha256 = repoFp),
        )
        val gitApps = listOf(
            GitReleaseApp(
                id = "gh-ok", provider = GitProvider.GITHUB, displayName = "Git App",
                repoUrl = "https://github.com/o/ok-repo", owner = "o", repo = "ok-repo",
                pinnedPackageName = "org.git.app", pinnedSignerSha256 = signerA,
                lastInstalledTag = "v1.0.0", lastInstalledReleaseId = "9001001",
            ),
            GitReleaseApp(
                id = "gh-disabled", provider = GitProvider.GITHUB, displayName = "Disabled App",
                repoUrl = "https://github.com/o/ok-repo", owner = "o", repo = "ok-repo",
                pinnedPackageName = "org.disabled.app", pinnedSignerSha256 = signerA,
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
        assertEquals(1, result.sourcesFailed)
        assertEquals(setOf("broken"), result.failedSourceIds)
        assertEquals(2, result.availableUpdates.size)
        assertEquals(listOf(pkgName, "org.git.app"), result.availableUpdates.map { it.packageName })
        assertEquals(2L, result.availableUpdates[0].availableVersionCode)
        assertEquals("v1.1.0", result.availableUpdates[1].availableVersionLabel)
    }

    @Test
    fun incompatibleGitReleaseClearsCacheAndFailedSourcesPreserveExistingUpdatesAndSnapshots() = runBlocking {
        val signerA = "A".repeat(64)
        val tempDir = Files.createTempDirectory("teleporter-fdroid-snap").toFile()
        try {
            val snapshotStore = FileFDroidSnapshotStore(tempDir)
            val manifest = json.parseToJsonElement(File(fixturesDir, "fixtures-manifest.json").readText()).jsonObject
            val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
            val pkgName = manifest["packageName"]!!.jsonPrimitive.content
            val fdroidBase = "https://fixtures.teleporter.studio/fdroid/repo"

            var fdroidCalls = 0
            val fdroidClient = object : FDroidHttpClient {
                override suspend fun <T> getStream(
                    url: String,
                    consumer: (statusCode: Int, bodyStream: InputStream) -> T,
                ): T {
                    fdroidCalls += 1
                    val (status, bytes) = when (url) {
                        "$fdroidBase/entry.jar" -> 200 to File(fixturesDir, "fdroid/entry.jar").readBytes()
                        "$fdroidBase/index-v2.json" -> 200 to File(fixturesDir, "fdroid/index-v2.json").readBytes()
                        else -> 404 to ByteArray(0)
                    }
                    return ByteArrayInputStream(bytes).use { consumer(status, it) }
                }
            }

            val only32BitJson = """
                {
                  "id": 888,
                  "tag_name": "v2.0.0",
                  "name": "v2.0.0",
                  "draft": false,
                  "prerelease": false,
                  "assets": [
                    {"name": "legacy-armeabi-v7a.apk", "size": 100, "browser_download_url": "https://example.com/32.apk"}
                  ]
                }
            """.trimIndent()
            val gitClient = object : GitHttpClient {
                override suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse = when {
                    url.contains("only32") -> GitHttpResponse(200, mapOf("ETag" to "\"e32\"", "X-RateLimit-Remaining" to "42", "X-RateLimit-Limit" to "60"), only32BitJson)
                    else -> GitHttpResponse(429, mapOf("Retry-After" to "60"))
                }
            }

            val engine = UpdateCheckEngine(
                fdroidChecker = FDroidRepoChecker(fdroidClient),
                gitChecker = GitReleaseChecker(gitClient),
                snapshotStore = snapshotStore,
            )

            val installed = listOf(
                InstalledApp(pkgName, "Fixture App", 1, "1.0.0", signerSha256s = listOf(manifest["signerASha256"]!!.jsonPrimitive.content)),
                InstalledApp("org.only32", "Legacy 32", 1, "1.0.0", signerSha256s = listOf(signerA)),
                InstalledApp("org.throttled", "Throttled App", 1, "1.0.0", signerSha256s = listOf(signerA)),
                InstalledApp("org.ignored", "Ignored App", 1, "1.0.0", signerSha256s = listOf(signerA)),
            )
            val fdroidRepos = listOf(
                FDroidRepo(id = "fx", name = "F-Droid", url = fdroidBase, fingerprintSha256 = repoFp),
            )
            val gitApps = listOf(
                GitReleaseApp(
                    id = "gh-only32", provider = GitProvider.GITHUB, displayName = "Legacy 32",
                    repoUrl = "https://github.com/o/only32", owner = "o", repo = "only32",
                    pinnedPackageName = "org.only32", pinnedSignerSha256 = signerA,
                    latestReleaseId = "777", latestReleaseTag = "v1.5.0",
                ),
                GitReleaseApp(
                    id = "gh-throttled", provider = GitProvider.GITHUB, displayName = "Throttled App",
                    repoUrl = "https://github.com/o/throttled", owner = "o", repo = "throttled",
                    pinnedPackageName = "org.throttled", pinnedSignerSha256 = signerA,
                ),
            )
            val previouslyCachedUpdate = AvailableUpdate(
                packageName = "org.throttled", appName = "Throttled App",
                sourceId = "gh-throttled", sourceLabel = "GitHub (o/throttled)",
                installedVersionName = "1.0.0", installedVersionCode = 1,
                availableVersionLabel = "v1.2.0", availableVersionCode = null, detectedAt = 500L,
            )

            val run1 = engine.runCheck(
                installedApps = installed,
                deviceSdk = 37,
                supportedAbis = listOf("arm64-v8a"),
                fdroidRepos = fdroidRepos,
                gitApps = gitApps,
                ignoredPackages = setOf("org.ignored"),
                pinnedSources = emptyMap(),
                existingUpdates = listOf(previouslyCachedUpdate),
                nowEpochMillis = 1000L,
            )

            val only32CacheUpdate = run1.gitCacheUpdates.first { it.appId == "gh-only32" }
            assertTrue(only32CacheUpdate.clearCachedRelease)
            assertNull(only32CacheUpdate.releaseTag)
            assertFalse(run1.availableUpdates.any { it.packageName == "org.only32" })

            assertTrue(run1.availableUpdates.any { it.packageName == "org.throttled" && it.availableVersionLabel == "v1.2.0" })
            assertEquals(42, run1.latestGitHubRateLimit?.remaining)
            assertEquals(60, run1.latestGitHubRateLimit?.limit)
            assertTrue(run1.sourceIssues.any { it.contains("Throttled App") && it.contains("rate limit") })

            val callsBeforeRun2 = fdroidCalls
            val run2 = engine.runCheck(
                installedApps = installed,
                deviceSdk = 37,
                supportedAbis = listOf("arm64-v8a"),
                fdroidRepos = fdroidRepos,
                gitApps = emptyList(),
                ignoredPackages = setOf("org.ignored"),
                pinnedSources = emptyMap(),
                nowEpochMillis = 2000L,
            )
            assertEquals(callsBeforeRun2 + 1, fdroidCalls)
            assertTrue(run2.availableUpdates.any { it.packageName == pkgName && it.availableVersionCode == 2L })
            assertTrue(run2.sourceIssues.isEmpty())

            val matched = FDroidSourceMatcher.resolveMatchedRepos(
                fdroidRepos = fdroidRepos,
                installedApps = installed,
                readSnapshotJson = { repoId -> snapshotStore.read(repoId)?.filteredIndexV2Json },
            )
            assertEquals("F-Droid", matched[pkgName])
            val mismatchedInstalled = listOf(
                InstalledApp(pkgName, "Fixture App", 1, "1.0.0", signerSha256s = listOf("F".repeat(64))),
            )
            assertTrue(
                FDroidSourceMatcher.resolveMatchedRepos(
                    fdroidRepos = fdroidRepos,
                    installedApps = mismatchedInstalled,
                    readSnapshotJson = { repoId -> snapshotStore.read(repoId)?.filteredIndexV2Json },
                ).isEmpty()
            )
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun updateCheckEngineSurfacesSignatureMismatchOnFreshAnd304CachedChecks() = runBlocking {
        val signerPinned = "A".repeat(64)
        val signerInstalled = "B".repeat(64)
        val releaseJson = """
            {
              "id": 999,
              "tag_name": "v2.0.0",
              "name": "v2.0.0",
              "draft": false,
              "prerelease": false,
              "assets": [
                {"name": "app-arm64-v8a.apk", "size": 100, "browser_download_url": "https://example.com/app.apk"}
              ]
            }
        """.trimIndent()
        val gitClient = object : GitHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse =
                if (headers["If-None-Match"] == "\"sig\"") {
                    GitHttpResponse(304, mapOf("ETag" to "\"sig\""))
                } else {
                    GitHttpResponse(200, mapOf("ETag" to "\"sig\""), releaseJson)
                }
        }
        val engine = UpdateCheckEngine(
            fdroidChecker = FDroidRepoChecker(object : FDroidHttpClient {
                override suspend fun <T> getStream(
                    url: String,
                    consumer: (statusCode: Int, bodyStream: InputStream) -> T,
                ): T = ByteArrayInputStream(ByteArray(0)).use { consumer(404, it) }
            }),
            gitChecker = GitReleaseChecker(gitClient),
        )
        val installed = listOf(
            InstalledApp("org.sig.app", "Sig App", 1, "1.0.0", signerSha256s = listOf(signerInstalled)),
        )
        val baseApp = GitReleaseApp(
            id = "gh-sig",
            provider = GitProvider.GITHUB,
            displayName = "Sig App",
            repoUrl = "https://github.com/o/sig",
            owner = "o",
            repo = "sig",
            pinnedPackageName = "org.sig.app",
            pinnedSignerSha256 = signerPinned,
        )

        val fresh = engine.runCheck(
            installedApps = installed,
            deviceSdk = 36,
            supportedAbis = listOf("arm64-v8a"),
            fdroidRepos = emptyList(),
            gitApps = listOf(baseApp),
            ignoredPackages = emptySet(),
            pinnedSources = emptyMap(),
        )
        assertTrue(fresh.availableUpdates.isEmpty())
        assertEquals(0, fresh.sourcesFailed)
        assertTrue(fresh.sourceIssues.any { it.contains("Sig App") && it.contains("signature") })

        // 304 NotModified with a cached release also evaluates signer directly via GitUpdateEvaluator.
        val cached304 = engine.runCheck(
            installedApps = installed,
            deviceSdk = 36,
            supportedAbis = listOf("arm64-v8a"),
            fdroidRepos = emptyList(),
            gitApps = listOf(baseApp.copy(etag = "\"sig\"", latestReleaseId = "999", latestReleaseTag = "v2.0.0")),
            ignoredPackages = emptySet(),
            pinnedSources = emptyMap(),
        )
        assertTrue(cached304.availableUpdates.isEmpty())
        assertTrue(cached304.sourceIssues.any { it.contains("Sig App") && it.contains("signature") })
    }
}
