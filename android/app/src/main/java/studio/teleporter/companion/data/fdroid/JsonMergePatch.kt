package studio.teleporter.companion.data.fdroid

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

/**
 * Exact RFC 7396 JSON Merge Patch implementation for F-Droid Index v2 incremental diffs.
 */
object JsonMergePatch {
    fun merge(target: JsonElement, patch: JsonElement): JsonElement {
        if (patch !is JsonObject) {
            return patch
        }
        val base = if (target is JsonObject) LinkedHashMap(target) else LinkedHashMap()
        for ((key, value) in patch) {
            if (value is JsonNull) {
                base.remove(key)
            } else {
                val existing = base[key]
                base[key] = if (existing != null) {
                    merge(existing, value)
                } else {
                    merge(JsonObject(emptyMap()), value)
                }
            }
        }
        return JsonObject(base)
    }
}
