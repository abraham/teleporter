package studio.teleporter.companion.fdroid

import java.io.File
import java.nio.charset.StandardCharsets
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject

interface FDroidSnapshotStore {
    fun read(repoId: String): FDroidCheckState?
    fun write(repoId: String, state: FDroidCheckState)
}

@Serializable
private data class CachedFDroidSnapshot(
    val timestamp: Long,
    val coveredPackages: Set<String>,
    val filteredIndexV2Json: JsonObject? = null,
)

class FileFDroidSnapshotStore(private val cacheDir: File) : FDroidSnapshotStore {
    private val json = Json { ignoreUnknownKeys = true }

    override fun read(repoId: String): FDroidCheckState? {
        val file = fileFor(repoId)
        if (!file.isFile) return null
        return runCatching {
            val snap = json.decodeFromString(
                CachedFDroidSnapshot.serializer(),
                file.readText(StandardCharsets.UTF_8),
            )
            FDroidCheckState(
                timestamp = snap.timestamp,
                filteredIndexV2Json = snap.filteredIndexV2Json,
                coveredPackages = snap.coveredPackages,
            )
        }.getOrNull()
    }

    override fun write(repoId: String, state: FDroidCheckState) {
        cacheDir.mkdirs()
        val target = fileFor(repoId)
        val tmp = File(cacheDir, "${target.name}.${UUID.randomUUID()}.tmp")
        val snap = CachedFDroidSnapshot(
            timestamp = state.timestamp,
            coveredPackages = state.coveredPackages,
            filteredIndexV2Json = state.filteredIndexV2Json,
        )
        try {
            tmp.writeText(json.encodeToString(snap), StandardCharsets.UTF_8)
            try {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE,
                )
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                )
            }
        } finally {
            if (tmp.exists()) {
                tmp.delete()
            }
        }
    }

    private fun fileFor(repoId: String): File {
        val safe = repoId.replace(Regex("[^A-Za-z0-9._-]"), "_")
        return File(cacheDir, "$safe.snapshot.json")
    }
}
