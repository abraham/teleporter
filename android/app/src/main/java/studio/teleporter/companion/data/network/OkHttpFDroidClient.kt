package studio.teleporter.companion.data.network

import java.io.ByteArrayInputStream
import java.io.InputStream
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import studio.teleporter.companion.fdroid.FDroidHttpClient

class OkHttpFDroidClient(
    private val client: OkHttpClient = OkHttpClient(),
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : FDroidHttpClient {
    override suspend fun <T> getStream(
        url: String,
        consumer: (statusCode: Int, bodyStream: InputStream) -> T,
    ): T = withContext(ioDispatcher) {
        val request = Request.Builder().url(url).get().build()
        client.newCall(request).execute().use { response ->
            val stream = response.body?.byteStream() ?: ByteArrayInputStream(ByteArray(0))
            consumer(response.code, stream)
        }
    }
}
