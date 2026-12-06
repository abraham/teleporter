package studio.teleporter.companion

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import studio.teleporter.companion.domain.model.InstalledApp
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.sync.SyncCallerAccess
import studio.teleporter.companion.sync.SyncConfig
import studio.teleporter.companion.sync.SyncProtocolCodec
import studio.teleporter.companion.sync.SyncSocketFraming
import studio.teleporter.companion.sync.SyncSocketRequest
import studio.teleporter.companion.sync.SyncSocketResponse

class SyncProtocolTest {
    @Test
    fun callerAccessAllowsOnlyShellUidAndSelfUid() {
        assertTrue(SyncCallerAccess.isAllowed(callingUid = 2000, myUid = 10250))
        assertTrue(SyncCallerAccess.isAllowed(callingUid = 10250, myUid = 10250))
        assertFalse(SyncCallerAccess.isAllowed(callingUid = 10111, myUid = 10250))
        assertFalse(SyncCallerAccess.isAllowed(callingUid = 0, myUid = 10250))
    }

    @Test
    fun base64UrlCodecRoundTripsSyncConfigAndInstalledPackagesWithoutPaddingOrDelimiters() {
        val config = SyncConfig(
            schemaVersion = 1,
            updatedAt = "2026-12-04T19:00:00Z",
            fdroidRepos = listOf(
                FDroidRepoConfig(
                    id = "fdroid-official",
                    name = "F-Droid",
                    url = "https://f-droid.org/repo",
                    fingerprintSha256 = "A".repeat(64),
                )
            ),
            gitReleaseApps = listOf(
                GitReleaseAppConfig(
                    id = "gh-demo",
                    provider = GitProviderKind.GITHUB,
                    displayName = "Demo",
                    repoUrl = "https://github.com/o/demo",
                    owner = "o",
                    repo = "demo",
                    pinnedPackageName = "org.example.demo",
                    pinnedSignerSha256 = "B".repeat(64),
                    lastInstalledTag = "v1.2.3",
                    lastInstalledReleaseId = "42",
                    lastInstalledVersionCode = 12,
                )
            ),
            ignoredPackages = listOf("org.example.muted"),
            pinnedPackageSources = mapOf("org.example.demo" to "gh-demo"),
        )

        val encodedConfig = SyncProtocolCodec.encodeConfig(config)
        assertFalse(encodedConfig.contains('='))
        assertFalse(encodedConfig.contains('+'))
        assertFalse(encodedConfig.contains('/'))
        assertFalse(encodedConfig.contains(','))
        assertEquals(config, SyncProtocolCodec.decodeConfig(encodedConfig))

        val apps = listOf(
            InstalledApp(
                packageName = "org.example.demo",
                appName = "Demo",
                versionCode = 12,
                versionName = "1.2.3",
                initiatingPackageName = "com.android.shell",
                signerSha256s = listOf("B".repeat(64)),
            )
        )
        val encodedApps = SyncProtocolCodec.encodeInstalledPackages(apps)
        assertEquals(apps, SyncProtocolCodec.decodeInstalledPackages(encodedApps))

        val badVersion = SyncProtocolCodec.encodeBase64Url("""{"schemaVersion":99,"updatedAt":"2026-12-04T00:00:00Z"}""")
        try {
            SyncProtocolCodec.decodeConfig(badVersion)
            fail("Expected IllegalArgumentException for unsupported schemaVersion")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }

    @Test
    fun socketFramingRoundTripsValidatesLimitsAndHandlesStreamExchanges() {
        assertFalse(SyncProtocolCodec.exceedsBinderThreshold(256 * 1024))
        assertTrue(SyncProtocolCodec.exceedsBinderThreshold(256 * 1024 + 1))

        val req = SyncSocketRequest(method = SyncProtocolCodec.METHOD_PUSH_CONFIG, arg = "abc123")
        val reqOut = ByteArrayOutputStream()
        SyncSocketFraming.writeFrame(reqOut, SyncSocketFraming.encodeRequest(req))

        val respOut = ByteArrayOutputStream()
        SyncSocketFraming.handleStreamExchange(
            input = ByteArrayInputStream(reqOut.toByteArray()),
            output = respOut,
        ) { received ->
            assertEquals(req, received)
            SyncSocketResponse(ok = true, appliedUpdatedAt = "2026-12-04T20:00:00Z")
        }

        val respFrame = SyncSocketFraming.readFrame(ByteArrayInputStream(respOut.toByteArray()))
        val decodedResp = SyncSocketFraming.decodeResponse(respFrame)
        assertTrue(decodedResp.ok)
        assertEquals("2026-12-04T20:00:00Z", decodedResp.appliedUpdatedAt)

        try {
            SyncSocketFraming.readFrame(ByteArrayInputStream(byteArrayOf(0x00, 0x01)))
            fail("Expected EOFException on truncated header")
        } catch (_: EOFException) {
            // expected
        }

        try {
            SyncSocketFraming.readFrame(ByteArrayInputStream(byteArrayOf(0x7F, 0x00, 0x00, 0x00)))
            fail("Expected IOException on oversized frame")
        } catch (_: IOException) {
            // expected
        }

        val badReqOut = ByteArrayOutputStream()
        SyncSocketFraming.writeFrame(badReqOut, "not-json".toByteArray())
        val errRespOut = ByteArrayOutputStream()
        SyncSocketFraming.handleStreamExchange(
            input = ByteArrayInputStream(badReqOut.toByteArray()),
            output = errRespOut,
        ) { SyncSocketResponse(ok = true) }
        val errResp = SyncSocketFraming.decodeResponse(
            SyncSocketFraming.readFrame(ByteArrayInputStream(errRespOut.toByteArray()))
        )
        assertFalse(errResp.ok)
        assertTrue(!errResp.error.isNullOrBlank())
    }

    @Test
    fun syncConfigValidationRejectsUnknownFieldsPlaintextUrlsTraversalSlugsAndDuplicates() {
        val base = SyncConfig(
            schemaVersion = 1,
            updatedAt = "2026-12-04T19:00:00Z",
            fdroidRepos = listOf(
                FDroidRepoConfig(
                    id = "fdroid-official",
                    name = "F-Droid",
                    url = "https://f-droid.org/repo",
                    fingerprintSha256 = "A".repeat(64),
                ),
            ),
        )
        // Valid baseline passes
        SyncProtocolCodec.validateConfig(base)

        fun assertRejected(label: String, block: () -> Unit) {
            try {
                block()
                fail("Expected rejection for: $label")
            } catch (_: Exception) {
                // expected
            }
        }

        // Unknown JSON key rejected
        assertRejected("unknown top-level key") {
            val raw = """{"schemaVersion":1,"updatedAt":"2026-12-04T19:00:00Z","fdroidRepos":[],"gitReleaseApps":[],"ignoredPackages":[],"pinnedPackageSources":{},"evil":true}"""
            SyncProtocolCodec.decodeConfig(SyncProtocolCodec.encodeBase64Url(raw))
        }

        // Plaintext loopback F-Droid URL rejected
        assertRejected("plaintext loopback url") {
            SyncProtocolCodec.validateConfig(
                base.copy(
                    fdroidRepos = listOf(base.fdroidRepos.first().copy(url = "http://127.0.0.1:8080/repo")),
                ),
            )
        }

        // Duplicate F-Droid repo ID rejected
        assertRejected("duplicate fdroid id") {
            SyncProtocolCodec.validateConfig(base.copy(fdroidRepos = base.fdroidRepos + base.fdroidRepos))
        }

        // Path-traversal owner rejected
        assertRejected("owner path traversal") {
            SyncProtocolCodec.validateConfig(
                base.copy(
                    gitReleaseApps = listOf(
                        GitReleaseAppConfig(
                            id = "gh-bad",
                            provider = GitProviderKind.GITHUB,
                            displayName = "Bad",
                            repoUrl = "https://github.com/o/r",
                            owner = "..",
                            repo = "r",
                        ),
                    ),
                ),
            )
        }

        // Invalid package name in ignoredPackages rejected
        assertRejected("invalid ignored package name") {
            SyncProtocolCodec.validateConfig(base.copy(ignoredPackages = listOf("not a package")))
        }

        // Socket name & token helpers
        assertTrue(SyncProtocolCodec.isValidSocketName("teleporter_sync_0123456789abcdef01234567"))
        assertFalse(SyncProtocolCodec.isValidSocketName("teleporter_sync"))
        assertFalse(SyncProtocolCodec.isValidSocketName("chrome_devtools_remote"))
        assertTrue(SyncSocketFraming.tokensMatch("deadbeef", "deadbeef"))
        assertFalse(SyncSocketFraming.tokensMatch("deadbeef", "deadbeee"))
        assertFalse(SyncSocketFraming.tokensMatch("deadbeef", null))
    }
}
