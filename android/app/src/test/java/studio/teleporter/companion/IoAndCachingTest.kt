package studio.teleporter.companion

import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.concurrent.Executors
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import okhttp3.OkHttpClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.FDroidRepoEntity
import studio.teleporter.companion.data.fdroid.FDroidCheckState
import studio.teleporter.companion.data.fdroid.OkHttpFDroidClient
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.domain.FDroidSourceMatcher
import studio.teleporter.companion.ui.CachedAppIconLoader
import studio.teleporter.companion.worker.FDroidSnapshotCache

class IoAndCachingTest {
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun okHttpFDroidClientConsumesStreamOnIoDispatcherAndClosesResponse() = runBlocking {
        val serverSocket = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        val serverThread = Thread {
            repeat(2) {
                val sock = runCatching { serverSocket.accept() }.getOrNull() ?: return@Thread
                sock.use {
                    val buf = ByteArray(1024)
                    it.getInputStream().read(buf)
                    val body = "hello-fdroid".toByteArray(StandardCharsets.UTF_8)
                    val headers = "HTTP/1.1 200 OK\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
                    it.getOutputStream().write(headers.toByteArray(StandardCharsets.US_ASCII))
                    it.getOutputStream().write(body)
                    it.getOutputStream().flush()
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        val ioExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "test-io-worker").apply { isDaemon = true }
        }
        val ioDispatcher = ioExecutor.asCoroutineDispatcher()
        try {
            val okHttp = OkHttpClient()
            val client = OkHttpFDroidClient(client = okHttp, ioDispatcher = ioDispatcher)
            val url = "http://127.0.0.1:${serverSocket.localPort}/index-v2.json"

            var observedThreadName: String? = null
            val bodyText = client.getStream(url) { statusCode, bodyStream ->
                observedThreadName = Thread.currentThread().name
                assertEquals(200, statusCode)
                String(bodyStream.readBytes(), StandardCharsets.UTF_8)
            }
            assertEquals("hello-fdroid", bodyText)
            assertTrue(
                "Expected IO worker thread, got $observedThreadName",
                observedThreadName?.startsWith("test-io-worker") == true,
            )

            // Consumer exceptions propagate cleanly while still closing the HTTP response.
            val thrown = runCatching {
                client.getStream(url) { _, _ ->
                    throw IllegalStateException("consumer boom")
                }
            }.exceptionOrNull()
            assertNotNull(thrown)
            assertEquals("consumer boom", thrown!!.message)
        } finally {
            ioDispatcher.close()
            ioExecutor.shutdownNow()
            runCatching { serverSocket.close() }
            serverThread.join(1_000)
        }
    }

    @Test
    fun fdroidSnapshotCacheWritesAtomicallyWithoutLeavingTempFiles() {
        val tempDir = Files.createTempDirectory("teleporter-atomic-cache").toFile()
        try {
            val cache = FDroidSnapshotCache(tempDir)
            assertNull(cache.read("missing"))

            val jsonV1 = json.parseToJsonElement("""{"repo":{"timestamp":100},"packages":{}}""").jsonObject
            val jsonV2 = json.parseToJsonElement("""{"repo":{"timestamp":200},"packages":{}}""").jsonObject

            cache.write("repo/with:special", FDroidCheckState(timestamp = 100L, filteredIndexV2Json = jsonV1, coveredPackages = setOf("a")))
            assertEquals(100L, cache.read("repo/with:special")?.timestamp)

            // Overwrite atomically and confirm no leftover .tmp files remain.
            cache.write("repo/with:special", FDroidCheckState(timestamp = 200L, filteredIndexV2Json = jsonV2, coveredPackages = setOf("a", "b")))
            val reloaded = cache.read("repo/with:special")
            assertNotNull(reloaded)
            assertEquals(200L, reloaded!!.timestamp)
            assertEquals(setOf("a", "b"), reloaded.coveredPackages)
            assertTrue(tempDir.listFiles().orEmpty().none { it.name.endsWith(".tmp") })

            // Corrupt JSON returns null rather than throwing.
            File(tempDir, "corrupt.snapshot.json").writeText("{not-json", StandardCharsets.UTF_8)
            assertNull(cache.read("corrupt"))
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun fdroidSourceMatcherRespectsPriorityDisabledReposSignersAndV1Fallback() {
        val signerA = "A".repeat(64)
        val signerB = "B".repeat(64)

        val highPriorityRepo = FDroidRepoEntity(
            id = "repo-primary",
            name = "Primary",
            url = "https://primary.example/repo",
            fingerprintSha256 = signerA,
            enabled = true,
            priority = 0,
        )
        val secondaryRepo = FDroidRepoEntity(
            id = "repo-secondary",
            name = "Secondary",
            url = "https://secondary.example/repo",
            fingerprintSha256 = signerA,
            enabled = true,
            priority = 1,
        )
        val disabledRepo = FDroidRepoEntity(
            id = "repo-disabled",
            name = "Disabled",
            url = "https://disabled.example/repo",
            fingerprintSha256 = signerA,
            enabled = false,
            priority = 0,
        )

        val snapshots = mapOf(
            "repo-primary" to json.parseToJsonElement(
                """
                {
                  "repo": {"timestamp": 100, "name": {"en-US": "Primary"}},
                  "packages": {
                    "org.example.shared": {
                      "metadata": {"name": {"en-US": "Shared"}},
                      "versions": {
                        "v1": {
                          "file": {"name": "/a.apk", "sha256": "111", "size": 10},
                          "manifest": {"versionCode": 1, "versionName": "1.0", "signer": {"sha256": ["$signerA"]}}
                        }
                      }
                    }
                  }
                }
                """.trimIndent()
            ).jsonObject,
            "repo-secondary" to json.parseToJsonElement(
                """
                {
                  "repo": {"timestamp": 100, "name": {"en-US": "Secondary"}},
                  "packages": {
                    "org.example.shared": {
                      "metadata": {"name": {"en-US": "Shared"}},
                      "versions": {
                        "v1": {
                          "file": {"name": "/a.apk", "sha256": "111", "size": 10},
                          "manifest": {"versionCode": 1, "versionName": "1.0", "signer": {"sha256": ["$signerA"]}}
                        }
                      }
                    },
                    "org.example.mismatch": {
                      "metadata": {"name": {"en-US": "Mismatch"}},
                      "versions": {
                        "v1": {
                          "file": {"name": "/b.apk", "sha256": "222", "size": 10},
                          "manifest": {"versionCode": 1, "versionName": "1.0", "signer": {"sha256": ["$signerB"]}}
                        }
                      }
                    }
                  }
                }
                """.trimIndent()
            ).jsonObject,
            "repo-disabled" to json.parseToJsonElement(
                """
                {
                  "repo": {"timestamp": 100, "name": {"en-US": "Disabled"}},
                  "packages": {
                    "org.example.disabled": {
                      "metadata": {"name": {"en-US": "Disabled App"}},
                      "versions": {}
                    }
                  }
                }
                """.trimIndent()
            ).jsonObject,
        )

        val installed = listOf(
            InstalledAppInfo("org.example.shared", "Shared", 1, "1.0", signerSha256s = listOf(signerA)),
            InstalledAppInfo("org.example.mismatch", "Mismatch", 1, "1.0", signerSha256s = listOf(signerA)),
            InstalledAppInfo("org.example.disabled", "Disabled App", 1, "1.0", signerSha256s = listOf(signerA)),
            InstalledAppInfo("org.example.v1", "V1 App", 1, "1.0", signerSha256s = listOf(signerA)),
        )
        val updates = listOf(
            AvailableUpdateEntity(
                packageName = "org.example.v1",
                appName = "V1 App",
                sourceId = "repo-secondary",
                sourceLabel = "Secondary",
                installedVersionName = "1.0",
                installedVersionCode = 1,
                availableVersionLabel = "2.0",
                availableVersionCode = 2,
                detectedAt = 100L,
            ),
            AvailableUpdateEntity(
                packageName = "org.example.disabled",
                appName = "Disabled App",
                sourceId = "repo-disabled",
                sourceLabel = "Disabled",
                installedVersionName = "1.0",
                installedVersionCode = 1,
                availableVersionLabel = "2.0",
                availableVersionCode = 2,
                detectedAt = 100L,
            ),
        )

        val matched = FDroidSourceMatcher.resolveMatchedRepos(
            fdroidRepos = listOf(secondaryRepo, disabledRepo, highPriorityRepo),
            installedApps = installed,
            availableUpdates = updates,
            readSnapshotJson = snapshots::get,
        )

        assertEquals("Primary", matched["org.example.shared"])
        assertNull(matched["org.example.mismatch"])
        assertNull(matched["org.example.disabled"])
        assertEquals("Secondary", matched["org.example.v1"])
    }

    @Test
    fun cachedAppIconLoaderCachesEvictsByBudgetRunsOnIoAndSkipsFailures() = runBlocking {
        val ioExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "test-icon-io").apply { isDaemon = true }
        }
        val ioDispatcher = ioExecutor.asCoroutineDispatcher()
        try {
            var loadCalls = 0
            var observedThread: String? = null
            var failNext = false

            val loader = CachedAppIconLoader(
                maxBytes = 200,
                sizeOfEntry = { _: String -> 100 },
                loader = { pkg, size ->
                    loadCalls += 1
                    observedThread = Thread.currentThread().name
                    if (failNext) {
                        failNext = false
                        throw RuntimeException("icon missing")
                    }
                    "$pkg:$size"
                },
                ioDispatcher = ioDispatcher,
            )

            // First load decodes on ioDispatcher and populates cache; second hit avoids loader.
            assertNull(loader.getCached("org.a", 40))
            assertEquals("org.a:40", loader.load("org.a", 40))
            assertTrue(
                "Expected icon IO thread, got $observedThread",
                observedThread?.startsWith("test-icon-io") == true,
            )
            assertEquals("org.a:40", loader.getCached("org.a", 40))
            assertEquals("org.a:40", loader.load("org.a", 40))
            assertEquals(1, loadCalls)

            // Failures are not cached.
            failNext = true
            assertNull(loader.load("org.fail", 40))
            assertNull(loader.getCached("org.fail", 40))

            // Byte-budget LRU eviction: maxBytes=200 holds 2 entries of 100 bytes each; loading 3rd evicts LRU ("org.a").
            assertEquals("org.b:40", loader.load("org.b", 40))
            assertEquals("org.c:40", loader.load("org.c", 40))
            assertNull(loader.getCached("org.a", 40))
            assertEquals("org.b:40", loader.getCached("org.b", 40))
            assertEquals("org.c:40", loader.getCached("org.c", 40))

            // Per-package eviction removes all sizes for that package while keeping others.
            loader.evict("org.b")
            assertNull(loader.getCached("org.b", 40))
            assertEquals("org.c:40", loader.getCached("org.c", 40))

            loader.clear()
            assertNull(loader.getCached("org.c", 40))
        } finally {
            ioDispatcher.close()
            ioExecutor.shutdownNow()
        }
    }
}
