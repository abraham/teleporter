package studio.teleporter.companion.ui

import android.content.Context
import androidx.collection.LruCache
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.core.graphics.drawable.toBitmap
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

interface AppIconLoader {
    fun getCached(packageName: String, sizePx: Int): ImageBitmap?
    suspend fun loadIcon(packageName: String, sizePx: Int): ImageBitmap?
    fun evict(packageName: String)
    fun clear()
}

val LocalAppIconLoader = staticCompositionLocalOf<AppIconLoader?> { null }

/**
 * Memory-bounded `LruCache`-backed loader keyed by `(packageName, sizePx)` that executes decoding
 * on [ioDispatcher] and avoids caching transient load failures.
 */
class CachedAppIconLoader<T : Any>(
    maxBytes: Int = DEFAULT_MAX_CACHE_BYTES,
    private val sizeOfEntry: (T) -> Int,
    private val loader: (packageName: String, sizePx: Int) -> T?,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val cache = object : LruCache<String, T>(maxBytes) {
        override fun sizeOf(key: String, value: T): Int = sizeOfEntry(value).coerceAtLeast(1)
    }

    fun getCached(packageName: String, sizePx: Int): T? = cache[cacheKey(packageName, sizePx)]

    suspend fun load(packageName: String, sizePx: Int): T? {
        val key = cacheKey(packageName, sizePx)
        cache[key]?.let { return it }
        val loaded = withContext(ioDispatcher) {
            runCatching { loader(packageName, sizePx) }.getOrNull()
        }
        if (loaded != null) {
            cache.put(key, loaded)
        }
        return loaded
    }

    fun evict(packageName: String) {
        val prefix = "$packageName@"
        cache.snapshot().keys
            .filter { it.startsWith(prefix) }
            .forEach { cache.remove(it) }
    }

    fun clear() {
        cache.evictAll()
    }

    private fun cacheKey(packageName: String, sizePx: Int): String = "$packageName@$sizePx"

    companion object {
        const val DEFAULT_MAX_CACHE_BYTES = 4 * 1024 * 1024 // 4 MiB
    }
}

class PackageManagerAppIconLoader(
    context: Context,
    maxBytes: Int = CachedAppIconLoader.DEFAULT_MAX_CACHE_BYTES,
    ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : AppIconLoader {
    private val packageManager = context.applicationContext.packageManager
    private val delegate = CachedAppIconLoader(
        maxBytes = maxBytes,
        sizeOfEntry = { bitmap: ImageBitmap -> bitmap.width * bitmap.height * 4 },
        loader = { packageName, sizePx ->
            packageManager
                .getApplicationIcon(packageName)
                .toBitmap(width = sizePx, height = sizePx)
                .asImageBitmap()
        },
        ioDispatcher = ioDispatcher,
    )

    override fun getCached(packageName: String, sizePx: Int): ImageBitmap? =
        delegate.getCached(packageName, sizePx)

    override suspend fun loadIcon(packageName: String, sizePx: Int): ImageBitmap? =
        delegate.load(packageName, sizePx)

    override fun evict(packageName: String) {
        delegate.evict(packageName)
    }

    override fun clear() {
        delegate.clear()
    }
}
