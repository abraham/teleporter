package studio.teleporter.companion.data.network

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import studio.teleporter.companion.gitreleases.GitHttpClient
import studio.teleporter.companion.gitreleases.GitHttpResponse

class OkHttpGitHttpClient(
    private val client: OkHttpClient = OkHttpClient(),
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : GitHttpClient {
    override suspend fun get(url: String, headers: Map<String, String>): GitHttpResponse = withContext(ioDispatcher) {
        val builder = Request.Builder().url(url).get()
        for ((k, v) in headers) {
            builder.header(k, v)
        }
        client.newCall(builder.build()).execute().use { resp ->
            val headerMap = LinkedHashMap<String, String>()
            for (i in 0 until resp.headers.size) {
                headerMap[resp.headers.name(i)] = resp.headers.value(i)
            }
            GitHttpResponse(
                statusCode = resp.code,
                headers = headerMap,
                body = resp.body?.string().orEmpty(),
            )
        }
    }
}
