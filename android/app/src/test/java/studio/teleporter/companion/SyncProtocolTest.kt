package studio.teleporter.companion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.sync.FDroidRepoConfig
import studio.teleporter.companion.sync.GitProviderKind
import studio.teleporter.companion.sync.GitReleaseAppConfig
import studio.teleporter.companion.sync.SyncCallerAccess
import studio.teleporter.companion.sync.SyncConfig
import studio.teleporter.companion.sync.SyncProtocolCodec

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
            InstalledAppInfo(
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
}
