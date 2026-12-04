package studio.teleporter.companion.data.fdroid

import java.io.InputStream
import java.io.InputStreamReader
import java.nio.charset.StandardCharsets
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

data class StreamedV2Result(
    val index: FDroidFilteredIndex,
    /** Compact filtered `index-v2` JSON containing only `repo` + matched `packages` for future Merge Patch diffs. */
    val filteredRawJson: JsonObject,
)

/**
 * Streaming parsers for F-Droid Index v2 and Index v1 that skip all non-installed packages in O(1) memory.
 */
object FDroidStreamingParsers {
    private val json = Json { ignoreUnknownKeys = true }

    fun parseV2Streaming(
        inputStream: InputStream,
        installedPackages: Set<String>,
    ): StreamedV2Result {
        val reader = PullJsonReader(InputStreamReader(inputStream, StandardCharsets.UTF_8))
        var repoObject: JsonObject = JsonObject(emptyMap())
        val matchedPackages = LinkedHashMap<String, JsonObject>()

        try {
            reader.beginObject()
            while (reader.hasNextInObject()) {
                when (reader.nextName()) {
                    "repo" -> {
                        val el = reader.readJsonElement()
                        repoObject = el as? JsonObject
                            ?: throw FDroidException.ParseError("Expected object for 'repo'")
                    }
                    "packages" -> {
                        reader.beginObject()
                        while (reader.hasNextInObject()) {
                            val pkgName = reader.nextName()
                            if (pkgName in installedPackages) {
                                val pkgEl = reader.readJsonElement()
                                if (pkgEl is JsonObject) {
                                    matchedPackages[pkgName] = pkgEl
                                }
                            } else {
                                reader.skipValue()
                            }
                            reader.consumeCommaIfPresent()
                        }
                        reader.endObject()
                    }
                    else -> reader.skipValue()
                }
                reader.consumeCommaIfPresent()
            }
            reader.endObject()
        } catch (e: FDroidException) {
            throw e
        } catch (e: Exception) {
            throw FDroidException.ParseError("Failed to stream-parse index-v2.json: ${e.message}", e)
        }

        val filteredRoot = JsonObject(
            mapOf(
                "repo" to repoObject,
                "packages" to JsonObject(matchedPackages),
            )
        )
        return StreamedV2Result(
            index = decodeV2FromJsonObject(filteredRoot),
            filteredRawJson = filteredRoot,
        )
    }

    /**
     * Applies an RFC 7396 diff JSON onto a cached filtered `index-v2` root, keeping only [installedPackages].
     */
    fun applyV2Diff(
        previousFilteredRoot: JsonObject,
        diffJsonString: String,
        installedPackages: Set<String>,
    ): StreamedV2Result {
        val diffRoot = try {
            json.parseToJsonElement(diffJsonString) as? JsonObject
                ?: throw FDroidException.ParseError("Diff payload is not a JSON object")
        } catch (e: FDroidException) {
            throw e
        } catch (e: Exception) {
            throw FDroidException.ParseError("Invalid diff JSON: ${e.message}", e)
        }

        // Restrict diff packages to installedPackages before merging so cache remains tiny.
        val filteredDiffPackages = (diffRoot["packages"] as? JsonObject)
            ?.filterKeys { it in installedPackages }
            ?.let { JsonObject(it) }

        val prunedDiff = LinkedHashMap<String, JsonElement>()
        diffRoot["repo"]?.let { prunedDiff["repo"] = it }
        if (filteredDiffPackages != null) {
            prunedDiff["packages"] = filteredDiffPackages
        }

        val merged = JsonMergePatch.merge(previousFilteredRoot, JsonObject(prunedDiff)) as? JsonObject
            ?: throw FDroidException.ParseError("Merged diff result is not a JSON object")

        return StreamedV2Result(
            index = decodeV2FromJsonObject(merged),
            filteredRawJson = merged,
        )
    }

    fun decodeV2FromJsonObject(root: JsonObject): FDroidFilteredIndex {
        val repo = root["repo"] as? JsonObject
            ?: throw FDroidException.ParseError("Missing 'repo' in index-v2")
        val timestamp = repo["timestamp"]?.jsonPrimitive?.longOrNull
            ?: throw FDroidException.ParseError("Missing 'repo.timestamp' in index-v2")
        val repoName = FDroidLocalization.resolve(
            readLocalizedMap(repo["name"]),
            fallback = repo["address"]?.jsonPrimitive?.contentOrNull.orEmpty(),
        )

        val packagesObj = (root["packages"] as? JsonObject) ?: JsonObject(emptyMap())
        val apps = LinkedHashMap<String, FDroidMonitoredApp>()

        for ((packageName, pkgElement) in packagesObj) {
            val pkgObj = pkgElement as? JsonObject ?: continue
            val metadata = pkgObj["metadata"] as? JsonObject
            val name = FDroidLocalization.resolve(readLocalizedMap(metadata?.get("name")), fallback = packageName)
            val summary = FDroidLocalization.resolve(readLocalizedMap(metadata?.get("summary")))

            val versionsObj = pkgObj["versions"] as? JsonObject
            val versions = versionsObj?.values
                ?.mapNotNull { parseV2Version(packageName, it as? JsonObject) }
                ?.sortedWith(
                    compareByDescending<FDroidPackageVersion> { it.versionCode }
                        .thenBy { it.sha256 }
                )
                .orEmpty()

            apps[packageName] = FDroidMonitoredApp(
                packageName = packageName,
                name = name,
                summary = summary,
                versions = versions,
            )
        }

        return FDroidFilteredIndex(
            format = FDroidIndexFormat.V2,
            timestamp = timestamp,
            repoName = repoName,
            apps = apps,
        )
    }

    fun parseV1Streaming(
        inputStream: InputStream,
        installedPackages: Set<String>,
    ): FDroidFilteredIndex {
        val reader = PullJsonReader(InputStreamReader(inputStream, StandardCharsets.UTF_8))
        var timestamp: Long? = null
        var repoName = ""
        val appMeta = HashMap<String, Pair<String, String>>() // pkg -> (name, summary)
        val versionsByPkg = HashMap<String, List<FDroidPackageVersion>>()

        try {
            reader.beginObject()
            while (reader.hasNextInObject()) {
                when (reader.nextName()) {
                    "repo" -> {
                        val repoObj = reader.readJsonElement() as? JsonObject
                            ?: throw FDroidException.ParseError("Expected object for 'repo'")
                        timestamp = repoObj["timestamp"]?.jsonPrimitive?.longOrNull
                        repoName = repoObj["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                    }
                    "apps" -> {
                        reader.beginArray()
                        while (reader.hasNextInArray()) {
                            val appObj = reader.readJsonElement() as? JsonObject
                            val pkg = appObj?.get("packageName")?.jsonPrimitive?.contentOrNull
                            if (pkg != null && pkg in installedPackages) {
                                val name = appObj["name"]?.jsonPrimitive?.contentOrNull ?: pkg
                                val summary = appObj["summary"]?.jsonPrimitive?.contentOrNull.orEmpty()
                                appMeta[pkg] = name to summary
                            }
                            reader.consumeCommaIfPresent()
                        }
                        reader.endArray()
                    }
                    "packages" -> {
                        reader.beginObject()
                        while (reader.hasNextInObject()) {
                            val pkg = reader.nextName()
                            if (pkg in installedPackages) {
                                val arr = reader.readJsonElement() as? JsonArray
                                val parsedVersions = arr?.mapNotNull { parseV1Version(pkg, it as? JsonObject) }
                                    ?.sortedWith(
                                        compareByDescending<FDroidPackageVersion> { it.versionCode }
                                            .thenBy { it.sha256 }
                                    )
                                    .orEmpty()
                                versionsByPkg[pkg] = parsedVersions
                            } else {
                                reader.skipValue()
                            }
                            reader.consumeCommaIfPresent()
                        }
                        reader.endObject()
                    }
                    else -> reader.skipValue()
                }
                reader.consumeCommaIfPresent()
            }
            reader.endObject()
        } catch (e: FDroidException) {
            throw e
        } catch (e: Exception) {
            throw FDroidException.ParseError("Failed to stream-parse index-v1.json: ${e.message}", e)
        }

        val resolvedTimestamp = timestamp
            ?: throw FDroidException.ParseError("Missing 'repo.timestamp' in index-v1.json")

        val allMatched = appMeta.keys + versionsByPkg.keys
        val apps = LinkedHashMap<String, FDroidMonitoredApp>()
        for (pkg in allMatched) {
            val (name, summary) = appMeta[pkg] ?: (pkg to "")
            apps[pkg] = FDroidMonitoredApp(
                packageName = pkg,
                name = name,
                summary = summary,
                versions = versionsByPkg[pkg].orEmpty(),
            )
        }

        return FDroidFilteredIndex(
            format = FDroidIndexFormat.V1,
            timestamp = resolvedTimestamp,
            repoName = repoName,
            apps = apps,
        )
    }

    private fun parseV2Version(packageName: String, obj: JsonObject?): FDroidPackageVersion? {
        obj ?: return null
        val fileObj = obj["file"] as? JsonObject ?: return null
        val manifestObj = obj["manifest"] as? JsonObject ?: return null

        val apkPath = fileObj["name"]?.jsonPrimitive?.contentOrNull ?: return null
        val sha256 = fileObj["sha256"]?.jsonPrimitive?.contentOrNull?.lowercase() ?: return null
        val size = fileObj["size"]?.jsonPrimitive?.longOrNull ?: 0L
        val versionCode = manifestObj["versionCode"]?.jsonPrimitive?.longOrNull ?: return null
        val versionName = manifestObj["versionName"]?.jsonPrimitive?.contentOrNull.orEmpty()

        val usesSdk = manifestObj["usesSdk"] as? JsonObject
        val minSdk = usesSdk?.get("minSdkVersion")?.jsonPrimitive?.intOrNull
        val targetSdk = usesSdk?.get("targetSdkVersion")?.jsonPrimitive?.intOrNull
        val maxSdk = manifestObj["maxSdkVersion"]?.jsonPrimitive?.intOrNull

        val signerObj = manifestObj["signer"] as? JsonObject
        val signers = (signerObj?.get("sha256") as? JsonArray)
            ?.mapNotNull { it.jsonPrimitive.contentOrNull?.uppercase() }
            .orEmpty()

        val nativeCode = (manifestObj["nativecode"] as? JsonArray)
            ?.mapNotNull { it.jsonPrimitive.contentOrNull }
            .orEmpty()

        val whatsNew = readLocalizedMap(obj["whatsNew"])?.let { FDroidLocalization.resolve(it) }

        return FDroidPackageVersion(
            packageName = packageName,
            versionCode = versionCode,
            versionName = versionName,
            apkPath = apkPath,
            sha256 = sha256,
            size = size,
            minSdkVersion = minSdk,
            targetSdkVersion = targetSdk,
            maxSdkVersion = maxSdk,
            signerSha256s = signers,
            nativeCode = nativeCode,
            whatsNew = whatsNew,
        )
    }

    private fun parseV1Version(packageName: String, obj: JsonObject?): FDroidPackageVersion? {
        obj ?: return null
        val hashType = obj["hashType"]?.jsonPrimitive?.contentOrNull
        if (hashType != null && !hashType.equals("sha256", ignoreCase = true)) {
            return null
        }
        val rawApkName = obj["apkName"]?.jsonPrimitive?.contentOrNull ?: return null
        val hash = obj["hash"]?.jsonPrimitive?.contentOrNull?.lowercase() ?: return null
        val versionCode = obj["versionCode"]?.jsonPrimitive?.longOrNull ?: return null
        val versionName = obj["versionName"]?.jsonPrimitive?.contentOrNull.orEmpty()
        val size = obj["size"]?.jsonPrimitive?.longOrNull ?: 0L
        val minSdk = obj["minSdkVersion"]?.jsonPrimitive?.intOrNull
        val targetSdk = obj["targetSdkVersion"]?.jsonPrimitive?.intOrNull
        val maxSdk = obj["maxSdkVersion"]?.jsonPrimitive?.intOrNull
        val signer = obj["signer"]?.jsonPrimitive?.contentOrNull?.uppercase()?.let { listOf(it) }.orEmpty()
        val nativeCode = (obj["nativecode"] as? JsonArray)
            ?.mapNotNull { it.jsonPrimitive.contentOrNull }
            .orEmpty()

        return FDroidPackageVersion(
            packageName = packageName,
            versionCode = versionCode,
            versionName = versionName,
            apkPath = if (rawApkName.startsWith("/")) rawApkName else "/$rawApkName",
            sha256 = hash,
            size = size,
            minSdkVersion = minSdk,
            targetSdkVersion = targetSdk,
            maxSdkVersion = maxSdk,
            signerSha256s = signer,
            nativeCode = nativeCode,
        )
    }

    private fun readLocalizedMap(element: JsonElement?): Map<String, String>? {
        val obj = element as? JsonObject ?: return null
        return obj.mapNotNull { (k, v) ->
            (v as? JsonPrimitive)?.contentOrNull?.let { k to it }
        }.toMap()
    }
}
