package studio.teleporter.companion

import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.data.db.AvailableUpdateEntity
import studio.teleporter.companion.data.db.GitReleaseAppEntity
import studio.teleporter.companion.data.scanner.InstalledAppInfo
import studio.teleporter.companion.data.scanner.PackageScanner
import studio.teleporter.companion.data.scanner.SigningCertExtractor
import studio.teleporter.companion.receiver.PackageChangeAction
import studio.teleporter.companion.receiver.PackageChangeDecision
import studio.teleporter.companion.receiver.PendingUpdateReconciler

class PackageScannerTest {
    @Test
    fun signingCertExtractorComputesSha256AndSeparatesRotatedHistory() {
        val currentBytes = "leaf-cert-der".toByteArray()
        val pastBytes = "old-cert-der".toByteArray()

        val (current, past) = SigningCertExtractor.extractSha256Digests(
            currentCertBytes = listOf(currentBytes),
            historyCertBytes = listOf(pastBytes, currentBytes),
        )

        assertEquals(1, current.size)
        assertEquals(64, current[0].length)
        assertEquals(1, past.size)
        assertEquals(SigningCertExtractor.sha256Hex(pastBytes), past[0])
        assertFalse(past.contains(current[0]))
    }

    @Test
    fun installedAppMatchesCurrentAndRotatedSignersAndDetectsADBSideload() {
        val currentSig = "A".repeat(64)
        val rotatedSig = "B".repeat(64)
        val otherSig = "C".repeat(64)

        val app = InstalledAppInfo(
            packageName = "studio.teleporter.fixtureapp",
            appName = "Fixture App",
            versionCode = 2,
            versionName = "1.1.0",
            installerPackageName = null,
            initiatingPackageName = "com.android.shell",
            signerSha256s = listOf(currentSig),
            pastSignerSha256s = listOf(rotatedSig),
        )

        assertTrue(app.isADBSideloaded)
        assertTrue(app.matchesSigner(currentSig.lowercase()))
        assertTrue(app.matchesSigner(rotatedSig.chunked(2).joinToString(":")))
        assertFalse(app.matchesSigner(otherSig))

        assertTrue(PackageScanner.shouldInclude(isSystemApp = false, isUpdatedSystemApp = false, includeUpdatedSystemApps = false))
        assertFalse(PackageScanner.shouldInclude(isSystemApp = true, isUpdatedSystemApp = true, includeUpdatedSystemApps = false))
        assertTrue(PackageScanner.shouldInclude(isSystemApp = true, isUpdatedSystemApp = true, includeUpdatedSystemApps = true))
        assertFalse(PackageScanner.shouldInclude(isSystemApp = true, isUpdatedSystemApp = false, includeUpdatedSystemApps = true))
    }

    @Test
    fun packageChangeDecisionHandlesReplacingBroadcastsAndVersionClearRules() {
        assertEquals(
            PackageChangeAction.IGNORED,
            PackageChangeDecision.classify(Intent.ACTION_PACKAGE_REMOVED, isReplacing = true),
        )
        assertEquals(
            PackageChangeAction.REMOVED,
            PackageChangeDecision.classify(Intent.ACTION_PACKAGE_REMOVED, isReplacing = false),
        )
        assertEquals(
            PackageChangeAction.REPLACED,
            PackageChangeDecision.classify(Intent.ACTION_PACKAGE_REPLACED, isReplacing = true),
        )

        val fdroidPending = AvailableUpdateEntity(
            packageName = "org.example.app",
            appName = "Example",
            sourceId = "fdroid-official",
            sourceLabel = "F-Droid",
            installedVersionName = "1.0",
            installedVersionCode = 10,
            availableVersionLabel = "2.0",
            availableVersionCode = 20,
            detectedAt = 1000L,
        )
        assertFalse(PackageChangeDecision.shouldClearPendingUpdate(PackageChangeAction.REPLACED, fdroidPending, 15L))
        assertTrue(PackageChangeDecision.shouldClearPendingUpdate(PackageChangeAction.REPLACED, fdroidPending, 20L))
        assertTrue(PackageChangeDecision.shouldClearPendingUpdate(PackageChangeAction.REMOVED, fdroidPending, null))

        val gitPending = fdroidPending.copy(availableVersionCode = null)
        assertFalse(PackageChangeDecision.shouldClearPendingUpdate(PackageChangeAction.REPLACED, gitPending, 10L))
        assertTrue(PackageChangeDecision.shouldClearPendingUpdate(PackageChangeAction.REPLACED, gitPending, 11L))
    }

    @Test
    fun pendingUpdateReconcilerClearsUpdatedUninstalledAndTagMatchedPackages() {
        val pending = listOf(
            AvailableUpdateEntity(
                packageName = "org.fdroid.updated",
                appName = "FDroid Updated",
                sourceId = "fdroid-official",
                sourceLabel = "F-Droid",
                installedVersionName = "1.0",
                installedVersionCode = 10,
                availableVersionLabel = "2.0",
                availableVersionCode = 20,
                detectedAt = 1000L,
            ),
            AvailableUpdateEntity(
                packageName = "org.fdroid.stillold",
                appName = "FDroid Still Old",
                sourceId = "fdroid-official",
                sourceLabel = "F-Droid",
                installedVersionName = "1.0",
                installedVersionCode = 10,
                availableVersionLabel = "2.0",
                availableVersionCode = 20,
                detectedAt = 1000L,
            ),
            AvailableUpdateEntity(
                packageName = "org.removed.app",
                appName = "Removed App",
                sourceId = "fdroid-official",
                sourceLabel = "F-Droid",
                installedVersionName = "1.0",
                installedVersionCode = 1,
                availableVersionLabel = "2.0",
                availableVersionCode = 2,
                detectedAt = 1000L,
            ),
            AvailableUpdateEntity(
                packageName = "org.git.bumped",
                appName = "Git Bumped",
                sourceId = "gh-bumped",
                sourceLabel = "GitHub",
                installedVersionName = "1.0.0",
                installedVersionCode = 100,
                availableVersionLabel = "v1.1.0",
                availableVersionCode = null,
                detectedAt = 1000L,
            ),
            AvailableUpdateEntity(
                packageName = "org.git.tagmatched",
                appName = "Git Tag Matched",
                sourceId = "gh-tag",
                sourceLabel = "GitHub",
                installedVersionName = "1.0.0",
                installedVersionCode = 100,
                availableVersionLabel = "v1.2.0",
                availableVersionCode = null,
                detectedAt = 1000L,
            ),
        )

        val installed = listOf(
            InstalledAppInfo("org.fdroid.updated", "FDroid Updated", 20L, "2.0"),
            InstalledAppInfo("org.fdroid.stillold", "FDroid Still Old", 10L, "1.0"),
            InstalledAppInfo("org.git.bumped", "Git Bumped", 101L, "1.1.0"),
            InstalledAppInfo("org.git.tagmatched", "Git Tag Matched", 100L, "1.2.0"),
        )
        val gitApps = listOf(
            GitReleaseAppEntity(
                id = "gh-tag",
                provider = "github",
                displayName = "Git Tag Matched",
                repoUrl = "https://github.com/o/tag",
                owner = "o",
                repo = "tag",
                pinnedPackageName = "org.git.tagmatched",
                lastInstalledTag = "1.2.0",
            ),
        )

        val toClear = PendingUpdateReconciler.packagesToClear(pending, installed, gitApps)
        assertEquals(
            listOf("org.fdroid.updated", "org.removed.app", "org.git.bumped", "org.git.tagmatched"),
            toClear,
        )
    }
}
