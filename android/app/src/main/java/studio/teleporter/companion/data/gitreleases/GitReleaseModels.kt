package studio.teleporter.companion.data.gitreleases

sealed class GitReleaseException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidAssetFilterRegex(pattern: String, cause: Throwable) :
        GitReleaseException("Invalid regex '$pattern': ${cause.message}", cause)
    class Unauthorized : GitReleaseException("Authentication token rejected (HTTP 401)")
    class RepositoryNotFound(owner: String, repo: String) :
        GitReleaseException("Repository $owner/$repo not found (HTTP 404)")
    class RateLimited(val resetEpochSeconds: Long?, val apiMessage: String?) :
        GitReleaseException(apiMessage ?: "Git API rate limit exceeded")
    class HttpError(val url: String, val statusCode: Int) :
        GitReleaseException("HTTP $statusCode for $url")
    class ParseError(reason: String, cause: Throwable? = null) :
        GitReleaseException(reason, cause)
}

data class GitRateLimitInfo(
    val limit: Int? = null,
    val remaining: Int? = null,
    val resetEpochSeconds: Long? = null,
)

data class GitReleaseAssetInfo(
    val name: String,
    val size: Long = 0L,
    val downloadUrl: String,
) {
    val isApk: Boolean
        get() = name.lowercase().endsWith(".apk")
}

data class GitReleaseInfo(
    val id: String,
    val tagName: String,
    val name: String,
    val body: String,
    val isDraft: Boolean,
    val isPrerelease: Boolean,
    val publishedAt: String? = null,
    val assets: List<GitReleaseAssetInfo>,
) {
    val apkAssets: List<GitReleaseAssetInfo>
        get() = assets.filter { it.isApk }
}

sealed class GitReleaseCheckResult {
    data class NotModified(
        val etag: String?,
        val rateLimit: GitRateLimitInfo?,
    ) : GitReleaseCheckResult()

    data class Releases(
        val releases: List<GitReleaseInfo>,
        val etag: String?,
        val rateLimit: GitRateLimitInfo?,
    ) : GitReleaseCheckResult()
}

enum class DetectedAbi(val abiName: String) {
    ARM64_V8A("arm64-v8a"),
    ARMEABI_V7A("armeabi-v7a"),
    X86_64("x86_64"),
    X86("x86"),
    UNIVERSAL("universal"),
}

object ApkAssetMatcher {
    /**
     * Validates an optional user-supplied asset filter regex.
     * Returns `null` if blank or valid, or an error message if the regex syntax is invalid.
     */
    fun validateFilterRegex(pattern: String?): String? {
        if (pattern.isNullOrBlank()) return null
        return try {
            Regex(pattern)
            null
        } catch (e: Exception) {
            "Invalid asset filter regex: ${e.message?.lineSequence()?.firstOrNull() ?: "syntax error"}"
        }
    }

    fun selectBest(
        assets: List<GitReleaseAssetInfo>,
        supportedAbis: List<String>,
        assetFilterRegex: String? = null,
    ): GitReleaseAssetInfo? {
        var candidates = assets.filter { it.isApk }
        if (!assetFilterRegex.isNullOrBlank()) {
            val regex = try {
                Regex(assetFilterRegex)
            } catch (e: Exception) {
                throw GitReleaseException.InvalidAssetFilterRegex(assetFilterRegex, e)
            }
            candidates = candidates.filter { regex.containsMatchIn(it.name) }
        }

        val abiPriority = supportedAbis.mapIndexed { idx, abi -> abi.lowercase() to idx }.toMap()

        return candidates
            .mapNotNull { asset ->
                val detected = detectAbi(asset.name)
                val baseScore = when {
                    detected == DetectedAbi.UNIVERSAL -> 500
                    abiPriority.containsKey(detected.abiName.lowercase()) ->
                        1000 - (abiPriority.getValue(detected.abiName.lowercase()) * 100)
                    else -> return@mapNotNull null // Strictly exclude incompatible ABIs (e.g. 32-bit on 64-bit-only)
                }
                val debugPenalty = if (isDebugAsset(asset.name)) -300 else 0
                (baseScore + debugPenalty) to asset
            }
            .sortedWith(
                compareByDescending<Pair<Int, GitReleaseAssetInfo>> { it.first }
                    .thenBy(String.CASE_INSENSITIVE_ORDER) { it.second.name }
            )
            .firstOrNull()
            ?.second
    }

    fun detectAbi(filename: String): DetectedAbi {
        val stem = filename.lowercase().removeSuffix(".apk")
        val tokens = stem.split(Regex("[^a-z0-9]+")).filter { it.isNotEmpty() }
        val joined = tokens.joinToString("-")

        return when {
            joined.contains("arm64-v8a") || "arm64" in tokens || "aarch64" in tokens || "arm64v8a" in tokens ->
                DetectedAbi.ARM64_V8A
            joined.contains("armeabi-v7a") || "armeabi" in tokens || "armv7a" in tokens || "armv7" in tokens || "arm32" in tokens ->
                DetectedAbi.ARMEABI_V7A
            joined.contains("x86-64") || "x86_64" in tokens || "amd64" in tokens || "x64" in tokens ->
                DetectedAbi.X86_64
            "x86" in tokens || "i686" in tokens ->
                DetectedAbi.X86
            else -> DetectedAbi.UNIVERSAL
        }
    }

    private fun isDebugAsset(filename: String): Boolean {
        val tokens = filename.lowercase().removeSuffix(".apk").split(Regex("[^a-z0-9]+"))
        return "debug" in tokens || "unsigned" in tokens
    }
}

object VersionComparator {
    data class ParsedVersion(
        val components: List<Int>,
        val prerelease: String?,
    ) : Comparable<ParsedVersion> {
        override fun compareTo(other: ParsedVersion): Int {
            val max = maxOf(components.size, other.components.size)
            for (i in 0 until max) {
                val l = components.getOrElse(i) { 0 }
                val r = other.components.getOrElse(i) { 0 }
                if (l != r) return l.compareTo(r)
            }
            return when {
                prerelease == null && other.prerelease == null -> 0
                prerelease != null && other.prerelease == null -> -1
                prerelease == null && other.prerelease != null -> 1
                else -> compareNatural(prerelease!!, other.prerelease!!)
            }
        }
    }

    private val FIRST_NUM_REGEX = Regex("\\d+(?:\\.\\d+)*")
    private val VALID_PREFIX_REGEX = Regex("^[A-Za-z._-]*$")

    fun parse(raw: String): ParsedVersion? {
        var s = raw.trim()
        if (s.isEmpty()) return null
        val match = FIRST_NUM_REGEX.find(s) ?: return null
        val prefix = s.substring(0, match.range.first)
        if (!VALID_PREFIX_REGEX.matches(prefix)) return null
        s = s.substring(match.range.first)

        val withoutBuild = s.substringBefore('+')
        val core = withoutBuild.substringBefore('-')
        val pre = if ('-' in withoutBuild) withoutBuild.substringAfter('-') else null
        val parts = core.split('.').map { it.toIntOrNull() ?: return null }
        if (parts.isEmpty()) return null
        return ParsedVersion(parts, pre)
    }

    fun normalizeTag(tag: String): String {
        val t = tag.trim().lowercase()
        return if (t.startsWith("v") && t.length > 1 && t[1].isDigit()) t.substring(1) else t
    }

    private fun compareNatural(a: String, b: String): Int {
        val aTokens = Regex("\\d+|\\D+").findAll(a.lowercase()).map { it.value }.toList()
        val bTokens = Regex("\\d+|\\D+").findAll(b.lowercase()).map { it.value }.toList()
        val max = minOf(aTokens.size, bTokens.size)
        for (i in 0 until max) {
            val an = aTokens[i].toIntOrNull()
            val bn = bTokens[i].toIntOrNull()
            val cmp = if (an != null && bn != null) an.compareTo(bn) else aTokens[i].compareTo(bTokens[i])
            if (cmp != 0) return cmp
        }
        return aTokens.size.compareTo(bTokens.size)
    }
}
