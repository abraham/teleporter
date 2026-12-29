package studio.teleporter.companion

import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.net.Uri
import android.os.Bundle
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import studio.teleporter.companion.sync.SyncProtocolCodec
import studio.teleporter.companion.sync.SyncSocketFraming
import studio.teleporter.companion.sync.SyncSocketRequest

@RunWith(AndroidJUnit4::class)
class SyncContentProviderInstrumentedTest {
    private val authorityUri = Uri.parse("content://${SyncProtocolCodec.AUTHORITY}")

    @Test
    fun pingPullPushAndInstalledPackagesWorkForSelfCaller() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val resolver = context.contentResolver

        val ping = resolver.call(authorityUri, SyncProtocolCodec.METHOD_PING, null, null)
        assertNotNull(ping)
        assertTrue(ping!!.getBoolean("ok"))
        assertEquals(SyncProtocolCodec.PROTOCOL_VERSION, ping.getInt("protocolVersion"))
        assertTrue(ping.getLong("companionVersionCode") > 0L)

        val pulled = resolver.call(authorityUri, SyncProtocolCodec.METHOD_PULL_CONFIG, null, null)
        assertNotNull(pulled)
        assertTrue(pulled!!.getBoolean("ok"))
        val originalBase64 = pulled.getString("configBase64")
        assertNotNull(originalBase64)
        val originalConfig = SyncProtocolCodec.decodeConfig(originalBase64!!)
        assertEquals(1, originalConfig.schemaVersion)

        try {
            // Missing arg is rejected cleanly.
            val missingArg = resolver.call(authorityUri, SyncProtocolCodec.METHOD_PUSH_CONFIG, null, null)
            assertNotNull(missingArg)
            assertFalse(missingArg!!.getBoolean("ok"))

            // Round-tripping the current config succeeds.
            val pushOk = resolver.call(authorityUri, SyncProtocolCodec.METHOD_PUSH_CONFIG, originalBase64, null)
            assertNotNull(pushOk)
            assertTrue(pushOk!!.getBoolean("ok"))
            assertEquals(originalConfig.updatedAt, pushOk.getString("appliedUpdatedAt"))

            // The revision from pullConfig is accepted; an outdated one is rejected with a machine-readable code.
            fun pushExpecting(revision: String?) = resolver.call(
                authorityUri,
                SyncProtocolCodec.METHOD_PUSH_CONFIG,
                originalBase64,
                Bundle().apply { putString(SyncProtocolCodec.EXTRA_EXPECTED_REVISION, revision) },
            )!!
            assertTrue(pushExpecting(pulled.getString("configRevision")!!).getBoolean("ok"))
            val stale = pushExpecting("0".repeat(64))
            assertFalse(stale.getBoolean("ok"))
            assertEquals(SyncProtocolCodec.ERROR_CONFIG_CHANGED, stale.getString("errorCode"))
        } finally {
            resolver.call(authorityUri, SyncProtocolCodec.METHOD_PUSH_CONFIG, originalBase64, null)
        }

        val installedBundle = resolver.call(authorityUri, SyncProtocolCodec.METHOD_GET_INSTALLED_PACKAGES, null, null)
        assertNotNull(installedBundle)
        assertTrue(installedBundle!!.getBoolean("ok"))
        val apps = SyncProtocolCodec.decodeInstalledPackages(installedBundle.getString("packagesBase64")!!)
        assertTrue(apps.any { it.packageName == context.packageName })

        val unknown = resolver.call(authorityUri, "unsupportedMethod", null, null)
        assertNotNull(unknown)
        assertFalse(unknown!!.getBoolean("ok"))

        // Start per-session abstract socket fallback server and verify mutual session-token auth.
        val started = resolver.call(authorityUri, SyncProtocolCodec.METHOD_START_SOCKET_SERVER, null, null)
        assertNotNull(started)
        assertTrue(started!!.getBoolean("ok"))
        val socketName = started.getString("socketName")
        val sessionToken = started.getString("sessionToken")
        assertNotNull(socketName)
        assertNotNull(sessionToken)
        assertTrue(SyncProtocolCodec.isValidSocketName(socketName!!))

        // Unauthorized request without sessionToken is rejected.
        LocalSocket().use { socket ->
            socket.connect(LocalSocketAddress(socketName, LocalSocketAddress.Namespace.ABSTRACT))
            val unauthReq = SyncSocketFraming.encodeRequest(SyncSocketRequest(method = SyncProtocolCodec.METHOD_PING))
            SyncSocketFraming.writeFrame(socket.outputStream, unauthReq)
            val resp = SyncSocketFraming.decodeResponse(SyncSocketFraming.readFrame(socket.inputStream))
            assertFalse(resp.ok)
        }

        // Authorized request with sessionToken succeeds and echoes the token.
        LocalSocket().use { socket ->
            socket.connect(LocalSocketAddress(socketName, LocalSocketAddress.Namespace.ABSTRACT))
            val reqBytes = SyncSocketFraming.encodeRequest(
                SyncSocketRequest(method = SyncProtocolCodec.METHOD_PING, sessionToken = sessionToken),
            )
            SyncSocketFraming.writeFrame(socket.outputStream, reqBytes)
            val respBytes = SyncSocketFraming.readFrame(socket.inputStream)
            val resp = SyncSocketFraming.decodeResponse(respBytes)
            assertTrue(resp.ok)
            assertEquals(SyncProtocolCodec.PROTOCOL_VERSION, resp.protocolVersion)
            assertEquals(sessionToken, resp.sessionToken)
        }
    }
}
