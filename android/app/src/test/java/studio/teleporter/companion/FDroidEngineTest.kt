package studio.teleporter.companion

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import studio.teleporter.companion.data.fdroid.FDroidCheckState
import studio.teleporter.companion.data.fdroid.FDroidException
import studio.teleporter.companion.data.fdroid.FDroidHttpClient
import studio.teleporter.companion.data.fdroid.FDroidIndexFormat
import studio.teleporter.companion.data.fdroid.FDroidRepoChecker
import studio.teleporter.companion.data.fdroid.FDroidStreamingParsers
import studio.teleporter.companion.data.fdroid.FDroidSyncOutcome
import studio.teleporter.companion.data.fdroid.JarVerifier
import studio.teleporter.companion.data.fdroid.JsonMergePatch
import studio.teleporter.companion.sync.FDroidRepoConfig

private class MockFDroidHttpClient(
    private val routes: Map<String, Pair<Int, ByteArray>>,
) : FDroidHttpClient {
    val requestedUrls = mutableListOf<String>()

    override suspend fun <T> getStream(
        url: String,
        consumer: (statusCode: Int, bodyStream: InputStream) -> T,
    ): T {
        requestedUrls.add(url)
        val (status, bytes) = routes[url] ?: (404 to ByteArray(0))
        return ByteArrayInputStream(bytes).use { stream -> consumer(status, stream) }
    }
}

class FDroidEngineTest {
    private val fixturesDir = File("../../shared/fixtures")
    private val json = Json { ignoreUnknownKeys = true }

    private fun loadManifest(): JsonObject =
        json.parseToJsonElement(File(fixturesDir, "fixtures-manifest.json").readText()).jsonObject

    private fun loadBytes(rel: String): ByteArray = File(fixturesDir, rel).readBytes()

    @Test
    fun jarVerifierValidatesSignedEntryJarAndRejectsWrongFingerprintOrTampering() {
        val manifest = loadManifest()
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val entryJar = loadBytes("fdroid/entry.jar")

        // Valid verification with colon-separated lowercase fingerprint
        val colonFp = repoFp.chunked(2).joinToString(":").lowercase()
        val verified = JarVerifier.verifyAndExtract(entryJar, "entry.json", colonFp)
        assertEquals(repoFp, verified.signerFingerprintSha256)
        assertTrue(String(verified.bytes).contains("/index-v2.json"))

        // Wrong pinned fingerprint throws FingerprintMismatch
        try {
            JarVerifier.verifyAndExtract(entryJar, "entry.json", "0".repeat(64))
            fail("Expected FingerprintMismatch")
        } catch (e: FDroidException.FingerprintMismatch) {
            assertEquals(repoFp, e.actual)
        }

        // Tampered entry.json bytes inside valid ZIP throws JarVerificationFailed
        val tampered = repackZipMutating(entryJar, "entry.json") { it + " ".toByteArray() }
        try {
            JarVerifier.verifyAndExtract(tampered, "entry.json", repoFp)
            fail("Expected JarVerificationFailed on tampered entry.json")
        } catch (_: FDroidException.JarVerificationFailed) {
            // expected
        }
    }

    @Test
    fun streamingV2ParserFiltersStrictlyToInstalledPackagesAndVerifiesSha256() = runBlocking {
        val manifest = loadManifest()
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val pkgName = manifest["packageName"]!!.jsonPrimitive.content
        val signerA = manifest["signerASha256"]!!.jsonPrimitive.content
        val currTs = manifest["fdroid"]!!.jsonObject["currentTimestamp"]!!.jsonPrimitive.long

        val baseUrl = "https://fixtures.teleporter.studio/fdroid/repo"
        val client = MockFDroidHttpClient(
            mapOf(
                "$baseUrl/entry.jar" to (200 to loadBytes("fdroid/entry.jar")),
                "$baseUrl/index-v2.json" to (200 to loadBytes("fdroid/index-v2.json")),
            )
        )
        val checker = FDroidRepoChecker(client)
        val repo = FDroidRepoConfig(id = "fx", name = "Fixture", url = baseUrl, fingerprintSha256 = repoFp)

        // When pkgName is NOT installed, streaming parse returns 0 apps while still verifying SHA-256!
        val emptyOutcome = checker.check(repo, installedPackages = setOf("com.other.unlisted"))
        val emptyUpdated = emptyOutcome as FDroidSyncOutcome.Updated
        assertTrue(emptyUpdated.index.apps.isEmpty())
        assertEquals(currTs, emptyUpdated.index.timestamp)

        // When pkgName IS installed, it is parsed with exact v1 & v2 metadata.
        val matchedOutcome = checker.check(repo, installedPackages = setOf(pkgName))
        val matched = matchedOutcome as FDroidSyncOutcome.Updated
        assertFalse(matched.usedDiff)
        assertEquals(FDroidIndexFormat.V2, matched.index.format)
        val app = matched.index.apps[pkgName]
        assertNotNull(app)
        assertEquals("Fixture App", app!!.name)
        assertEquals(2, app.versions.size)
        assertEquals(2L, app.versions[0].versionCode)
        assertEquals(listOf(signerA), app.versions[0].signerSha256s)
        assertEquals(listOf("arm64-v8a"), app.versions[0].nativeCode)
    }

    @Test
    fun v2SyncRejectsTamperedIndexChecksum() = runBlocking {
        val manifest = loadManifest()
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val baseUrl = "https://fixtures.teleporter.studio/fdroid/repo"

        val tamperedIndex = loadBytes("fdroid/index-v2.json").copyOf()
        val fIdx = tamperedIndex.indexOf('F'.code.toByte())
        tamperedIndex[fIdx] = 'G'.code.toByte()

        val client = MockFDroidHttpClient(
            mapOf(
                "$baseUrl/entry.jar" to (200 to loadBytes("fdroid/entry.jar")),
                "$baseUrl/index-v2.json" to (200 to tamperedIndex),
            )
        )
        val repo = FDroidRepoConfig(id = "fx", name = "Fixture", url = baseUrl, fingerprintSha256 = repoFp)

        try {
            FDroidRepoChecker(client).check(repo, installedPackages = setOf("studio.teleporter.fixtureapp"))
            fail("Expected ChecksumMismatch")
        } catch (_: FDroidException.ChecksumMismatch) {
            // expected
        }
    }

    @Test
    fun incrementalDiffSyncRollbackProtectionAndNewAppResync() = runBlocking {
        val manifest = loadManifest()
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val pkgName = manifest["packageName"]!!.jsonPrimitive.content
        val prevTs = manifest["fdroid"]!!.jsonObject["previousTimestamp"]!!.jsonPrimitive.long
        val currTs = manifest["fdroid"]!!.jsonObject["currentTimestamp"]!!.jsonPrimitive.long
        val v2Sha = manifest["apks"]!!.jsonObject["v2"]!!.jsonObject["sha256"]!!.jsonPrimitive.content

        val fullV2 = json.parseToJsonElement(String(loadBytes("fdroid/index-v2.json"))).jsonObject
        val revertPatch = json.parseToJsonElement(
            """
            {
              "repo": { "timestamp": $prevTs },
              "packages": {
                "$pkgName": {
                  "metadata": { "lastUpdated": $prevTs },
                  "versions": { "$v2Sha": null }
                }
              }
            }
            """.trimIndent()
        )
        val prevFiltered = JsonMergePatch.merge(fullV2, revertPatch) as JsonObject

        val baseUrl = "https://fixtures.teleporter.studio/fdroid/repo"
        val diffClient = MockFDroidHttpClient(
            mapOf(
                "$baseUrl/entry.jar" to (200 to loadBytes("fdroid/entry.jar")),
                "$baseUrl/diff/$prevTs.json" to (200 to loadBytes("fdroid/diff/$prevTs.json")),
                "$baseUrl/index-v2.json" to (200 to loadBytes("fdroid/index-v2.json")),
            )
        )
        val checker = FDroidRepoChecker(diffClient)
        val repo = FDroidRepoConfig(id = "fx", name = "Fixture", url = baseUrl, fingerprintSha256 = repoFp)

        // 1. Incremental diff applies cleanly without requesting full index-v2.json!
        val diffOutcome = checker.check(
            repo = repo,
            installedPackages = setOf(pkgName),
            previousState = FDroidCheckState(
                timestamp = prevTs,
                filteredIndexV2Json = prevFiltered,
                coveredPackages = setOf(pkgName),
            ),
        ) as FDroidSyncOutcome.Updated
        assertTrue(diffOutcome.usedDiff)
        assertEquals(currTs, diffOutcome.index.timestamp)
        assertEquals(2, diffOutcome.index.apps[pkgName]!!.versions.size)
        assertFalse(diffClient.requestedUrls.contains("$baseUrl/index-v2.json"))

        // 2. Equal timestamp & covered packages -> NotModified.
        val unchanged = checker.check(
            repo = repo,
            installedPackages = setOf(pkgName),
            previousState = FDroidCheckState(
                timestamp = currTs,
                filteredIndexV2Json = diffOutcome.filteredIndexV2Json,
                coveredPackages = setOf(pkgName),
            ),
        )
        assertEquals(FDroidSyncOutcome.NotModified(currTs), unchanged)

        // 3. New package installed that wasn't in coveredPackages -> fetches full index-v2.json even at same timestamp.
        val resync = checker.check(
            repo = repo,
            installedPackages = setOf(pkgName, "org.newly.installed"),
            previousState = FDroidCheckState(
                timestamp = currTs,
                filteredIndexV2Json = diffOutcome.filteredIndexV2Json,
                coveredPackages = setOf(pkgName),
            ),
        ) as FDroidSyncOutcome.Updated
        assertFalse(resync.usedDiff)
        assertTrue(diffClient.requestedUrls.contains("$baseUrl/index-v2.json"))

        // 4. Older timestamp than cached -> TimestampRollback rejected.
        try {
            checker.check(
                repo = repo,
                installedPackages = setOf(pkgName),
                previousState = FDroidCheckState(timestamp = currTs + 1000L, coveredPackages = setOf(pkgName)),
            )
            fail("Expected TimestampRollback")
        } catch (_: FDroidException.TimestampRollback) {
            // expected
        }
    }

    @Test
    fun indexV1FallbackParsesFilteredInstalledPackagesAndEnforcesRollback() = runBlocking {
        val manifest = loadManifest()
        val repoFp = manifest["repoCertSha256"]!!.jsonPrimitive.content
        val pkgName = manifest["packageName"]!!.jsonPrimitive.content
        val signerA = manifest["signerASha256"]!!.jsonPrimitive.content
        val currTs = manifest["fdroid"]!!.jsonObject["currentTimestamp"]!!.jsonPrimitive.long

        val baseUrl = "https://fixtures.teleporter.studio/fdroid/repo"
        val client = MockFDroidHttpClient(
            mapOf(
                "$baseUrl/index-v1.jar" to (200 to loadBytes("fdroid/index-v1.jar")),
            )
        )
        val checker = FDroidRepoChecker(client)
        val repo = FDroidRepoConfig(id = "fx-v1", name = "Fixture v1", url = baseUrl, fingerprintSha256 = repoFp)

        val outcome = checker.check(repo, installedPackages = setOf(pkgName)) as FDroidSyncOutcome.Updated
        assertEquals(FDroidIndexFormat.V1, outcome.index.format)
        assertEquals(currTs, outcome.index.timestamp)
        val app = outcome.index.apps[pkgName]!!
        assertEquals(1, app.versions.size)
        assertEquals(2L, app.versions[0].versionCode)
        assertEquals(listOf(signerA), app.versions[0].signerSha256s)

        try {
            checker.check(
                repo = repo,
                installedPackages = setOf(pkgName),
                previousState = FDroidCheckState(timestamp = currTs + 500L, coveredPackages = setOf(pkgName)),
            )
            fail("Expected TimestampRollback on v1")
        } catch (_: FDroidException.TimestampRollback) {
            // expected
        }
    }

    private fun repackZipMutating(
        zipBytes: ByteArray,
        targetName: String,
        transform: (ByteArray) -> ByteArray,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        ZipInputStream(ByteArrayInputStream(zipBytes)).use { zis ->
            ZipOutputStream(out).use { zos ->
                while (true) {
                    val entry = zis.nextEntry ?: break
                    val data = zis.readBytes()
                    val newData = if (entry.name == targetName) transform(data) else data
                    zos.putNextEntry(ZipEntry(entry.name))
                    zos.write(newData)
                    zos.closeEntry()
                }
            }
        }
        return out.toByteArray()
    }
}
