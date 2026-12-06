package studio.teleporter.companion

import java.io.BufferedReader
import java.io.Closeable
import java.io.File
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.network.OkHttpFDroidClient
import studio.teleporter.companion.data.network.OkHttpGitHttpClient
import studio.teleporter.companion.domain.engine.NotificationDecision
import studio.teleporter.companion.domain.engine.NotificationDeduplicator
import studio.teleporter.companion.domain.engine.PendingUpdateReconciler
import studio.teleporter.companion.domain.engine.UpdateCheckEngine
import studio.teleporter.companion.domain.model.FDroidRepo
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.domain.model.GitReleaseApp
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.domain.model.NotificationHistory
import studio.teleporter.companion.fdroid.FDroidRepoChecker
import studio.teleporter.companion.fdroid.FileFDroidSnapshotStore
import studio.teleporter.companion.gitreleases.GitReleaseChecker

private data class LocalHttpResponse(
    val statusCode: Int,
    val contentType: String = "application/octet-stream",
    val headers: Map<String, String> = emptyMap(),
    val body: ByteArray = ByteArray(0),
)

private class LocalLoopbackHttpServer(
    private val handler: (path: String, headers: Map<String, String>) -> LocalHttpResponse,
) : Closeable {
    private val serverSocket = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
    private val running = AtomicBoolean(true)

    val port: Int get() = serverSocket.localPort
    val baseUrl: String get() = "http://127.0.0.1:$port"

    init {
        Thread(
            {
                while (running.get()) {
                    val client = try {
                        serverSocket.accept()
                    } catch (_: Exception) {
                        break
                    }
                    Thread {
                        client.use { sock ->
                            sock.soTimeout = 5000
                            val reader = BufferedReader(InputStreamReader(sock.getInputStream(), StandardCharsets.US_ASCII))
                            val requestLine = reader.readLine() ?: return@use
                            val path = requestLine.split(' ').getOrNull(1) ?: return@use
                            val reqHeaders = LinkedHashMap<String, String>()
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                val colon = line.indexOf(':')
                                if (colon > 0) {
                                    reqHeaders[line.substring(0, colon).trim().lowercase()] =
                                        line.substring(colon + 1).trim()
                                }
                            }
                            val resp = handler(path, reqHeaders)
                            val reason = when (resp.statusCode) {
                                200 -> "OK"
                                304 -> "Not Modified"
                                404 -> "Not Found"
                                else -> "Status"
                            }
                            val sb = StringBuilder()
                            sb.append("HTTP/1.1 ${resp.statusCode} $reason\r\n")
                            sb.append("Connection: close\r\n")
                            if (resp.statusCode != 304) {
                                sb.append("Content-Type: ${resp.contentType}\r\n")
                                sb.append("Content-Length: ${resp.body.size}\r\n")
                            }
                            for ((k, v) in resp.headers) {
                                sb.append("$k: $v\r\n")
                            }
                            sb.append("\r\n")
                            val out = sock.getOutputStream()
                            out.write(sb.toString().toByteArray(StandardCharsets.US_ASCII))
                            if (resp.statusCode != 304 && resp.body.isNotEmpty()) {
                                out.write(resp.body)
                            }
                            out.flush()
                        }
                    }.apply { isDaemon = true }.start()
                }
            },
            "teleporter-test-http",
        ).apply { isDaemon = true }.start()
    }

    override fun close() {
        running.set(false)
        runCatching { serverSocket.close() }
    }
}

/**
 * Automated end-to-end integration test exercising real OkHttp networking against a live local
 * loopback HTTP server serving the signed F-Droid repo (`entry.jar` + `index-v2.json`) and
 * mock GitHub Releases API (with `ETag` / `304 Not Modified`), verifying unified update detection,
 * notification deduplication, and post-update pending-update reconciliation.
 */
class EndToEndIntegrationTest {
    private val fixturesDir = File("../../shared/fixtures")
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun liveLocalServerFDroidAndGitHubEtagFlowAndPostUpdateClear() = runBlocking {
        val manifest = json.parseToJsonElement(File(fixturesDir, "fixtures-manifest.json").readText()).jsonObject
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val signerA = manifest["signerASha256"]!!.jsonPrimitive.content
        val pkgName = manifest["packageName"]!!.jsonPrimitive.content

        val entryJar = File(fixturesDir, "fdroid/entry.jar").readBytes()
        val indexV2 = File(fixturesDir, "fdroid/index-v2.json").readBytes()
        val latestReleaseJson = File(fixturesDir, "github/latest-release.json").readBytes()

        val gitEtag = AtomicReference("\"gh-live-v1\"")
        val status304Count = AtomicInteger(0)

        val server = LocalLoopbackHttpServer { path, headers ->
            when (path) {
                "/fdroid/repo/entry.jar" -> LocalHttpResponse(
                    statusCode = 200,
                    contentType = "application/java-archive",
                    body = entryJar,
                )
                "/fdroid/repo/index-v2.json" -> LocalHttpResponse(
                    statusCode = 200,
                    contentType = "application/json",
                    body = indexV2,
                )
                "/repos/teleporter-studio/fixture-app/releases/latest" -> {
                    val currentEtag = gitEtag.get()
                    if (headers["if-none-match"] == currentEtag) {
                        status304Count.incrementAndGet()
                        LocalHttpResponse(
                            statusCode = 304,
                            headers = mapOf("ETag" to currentEtag),
                        )
                    } else {
                        LocalHttpResponse(
                            statusCode = 200,
                            contentType = "application/json",
                            headers = mapOf(
                                "ETag" to currentEtag,
                                "X-RateLimit-Limit" to "60",
                                "X-RateLimit-Remaining" to "58",
                            ),
                            body = latestReleaseJson,
                        )
                    }
                }
                else -> LocalHttpResponse(statusCode = 404)
            }
        }

        val tempDir = Files.createTempDirectory("teleporter-android-e2e").toFile()
        try {
            val baseUrl = server.baseUrl
            val snapshotStore = FileFDroidSnapshotStore(tempDir)
            val engine = UpdateCheckEngine(
                fdroidChecker = FDroidRepoChecker(OkHttpFDroidClient(), allowInsecureLoopback = true),
                gitChecker = GitReleaseChecker(
                    httpClient = OkHttpGitHttpClient(),
                    githubApiBaseUrl = baseUrl,
                ),
                snapshotStore = snapshotStore,
            )

            val installedV1 = listOf(
                InstalledApp(
                    packageName = pkgName,
                    appName = "Fixture App",
                    versionCode = 1L,
                    versionName = "1.0.0",
                    signerSha256s = listOf(signerA),
                ),
                InstalledApp(
                    packageName = "org.git.fixture",
                    appName = "Git Fixture",
                    versionCode = 1L,
                    versionName = "1.0.0",
                    signerSha256s = listOf(signerA),
                ),
            )
            val fdroidRepos = listOf(
                FDroidRepo(
                    id = "fdroid-local",
                    name = "Local F-Droid",
                    url = "$baseUrl/fdroid/repo",
                    fingerprintSha256 = repoFp,
                ),
            )
            val gitApps = listOf(
                GitReleaseApp(
                    id = "gh-fixture",
                    provider = GitProvider.GITHUB,
                    displayName = "Git Fixture",
                    repoUrl = "https://github.com/teleporter-studio/fixture-app",
                    owner = "teleporter-studio",
                    repo = "fixture-app",
                    pinnedPackageName = "org.git.fixture",
                    pinnedSignerSha256 = signerA,
                    lastInstalledTag = "v1.0.0",
                    lastInstalledReleaseId = "9001001",
                ),
            )

            // 1. Initial live check over OkHttp detects both F-Droid v2 and GitHub v1.1.0 updates!
            val run1 = engine.runCheck(
                installedApps = installedV1,
                deviceSdk = 37,
                supportedAbis = listOf("arm64-v8a"),
                fdroidRepos = fdroidRepos,
                gitApps = gitApps,
                ignoredPackages = emptySet(),
                pinnedSources = emptyMap(),
                nowEpochMillis = 1_700_000_000_000L,
            )
            assertEquals(0, run1.sourcesFailed)
            assertEquals(2, run1.availableUpdates.size)
            assertEquals(58, run1.latestGitHubRateLimit?.remaining)

            // Notification decision posts a single grouped notification for both updates.
            val notif1 = NotificationDeduplicator.decide(
                updates = run1.availableUpdates,
                history = NotificationHistory(),
                nowEpochMillis = 1_700_000_000_000L,
                weeklyReminderEnabled = true,
            ) as NotificationDecision.Post
            assertEquals("2 app updates available", notif1.content.title)

            // 2. Second check with persisted ETag & F-Droid timestamp hits 304 Not Modified on GitHub!
            val updatedGitCache = run1.gitCacheUpdates.single()
            val gitAppsWithEtag = listOf(
                gitApps[0].copy(
                    etag = updatedGitCache.etag,
                    latestReleaseId = updatedGitCache.releaseId,
                    latestReleaseTag = updatedGitCache.releaseTag,
                    latestReleaseNotes = updatedGitCache.releaseNotes,
                ),
            )
            val run2 = engine.runCheck(
                installedApps = installedV1,
                deviceSdk = 37,
                supportedAbis = listOf("arm64-v8a"),
                fdroidRepos = fdroidRepos,
                gitApps = gitAppsWithEtag,
                ignoredPackages = emptySet(),
                pinnedSources = emptyMap(),
                nowEpochMillis = 1_700_000_060_000L,
            )
            assertEquals(1, status304Count.get())
            assertEquals(2, run2.availableUpdates.size)

            // 3. Simulate Mac Update All upgrading both packages -> PendingUpdateReconciler clears all updates -> notification cancels!
            val installedV2 = listOf(
                installedV1[0].copy(versionCode = 2L, versionName = "1.1.0"),
                installedV1[1].copy(versionCode = 2L, versionName = "1.1.0"),
            )
            val toClear = PendingUpdateReconciler.packagesToClear(run2.availableUpdates, installedV2)
            assertEquals(setOf(pkgName, "org.git.fixture"), toClear.toSet())
            val remaining = run2.availableUpdates.filter { it.packageName !in toClear }
            assertTrue(remaining.isEmpty())
            assertEquals(
                NotificationDecision.Cancel,
                NotificationDeduplicator.decide(
                    updates = remaining,
                    history = NotificationHistory(notif1.digest, 1_700_000_000_000L),
                    nowEpochMillis = 1_700_000_120_000L,
                    weeklyReminderEnabled = true,
                ),
            )
        } finally {
            server.close()
            tempDir.deleteRecursively()
        }
    }
}
