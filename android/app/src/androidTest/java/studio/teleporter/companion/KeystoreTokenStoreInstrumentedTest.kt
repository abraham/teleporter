package studio.teleporter.companion

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import studio.teleporter.companion.data.gitreleases.KeystoreTokenStore

@RunWith(AndroidJUnit4::class)
class KeystoreTokenStoreInstrumentedTest {
    private val context: Context
        get() = InstrumentationRegistry.getInstrumentation().targetContext

    private val testAccount = "instrumentation_test_account"

    @After
    fun tearDown() {
        KeystoreTokenStore(context).deleteToken(testAccount)
    }

    @Test
    fun encryptsPersistsOverwritesAndDeletesTokensUsingAndroidKeystore() {
        val store = KeystoreTokenStore(context)
        val secret = "ghp_test_token_1234567890"

        store.saveToken(testAccount, "  $secret  ")
        assertEquals(secret, store.readToken(testAccount))

        // Verify stored SharedPreferences payload is encrypted (not plaintext).
        val rawPrefs = context.getSharedPreferences("teleporter_encrypted_tokens", Context.MODE_PRIVATE)
        val storedCiphertext = rawPrefs.getString(testAccount, null)
        assertNotNull(storedCiphertext)
        assertNotEquals(secret, storedCiphertext)

        val updated = "ghp_rotated_token_9876543210"
        store.saveToken(testAccount, updated)
        assertEquals(updated, store.readToken(testAccount))

        // Blank token clears stored entry.
        store.saveToken(testAccount, "   ")
        assertNull(store.readToken(testAccount))
    }
}
