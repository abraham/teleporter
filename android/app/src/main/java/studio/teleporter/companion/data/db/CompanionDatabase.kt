package studio.teleporter.companion.data.db

import android.content.Context
import androidx.room.Database
import androidx.room.Room
import androidx.room.RoomDatabase

@Database(
    entities = [
        FDroidRepoEntity::class,
        GitReleaseAppEntity::class,
        AvailableUpdateEntity::class,
        IgnoredPackageEntity::class,
        PinnedSourceEntity::class,
    ],
    version = 1,
    exportSchema = false,
)
abstract class CompanionDatabase : RoomDatabase() {
    abstract fun dao(): CompanionDao

    companion object {
        private const val DB_NAME = "teleporter_companion.db"

        fun open(context: Context): CompanionDatabase =
            Room.databaseBuilder(
                context.applicationContext,
                CompanionDatabase::class.java,
                DB_NAME,
            ).build()

        fun inMemory(context: Context): CompanionDatabase =
            Room.inMemoryDatabaseBuilder(
                context.applicationContext,
                CompanionDatabase::class.java,
            ).allowMainThreadQueries().build()
    }
}
