package studio.teleporter.companion

import android.content.Context
import studio.teleporter.companion.data.db.CompanionDatabase
import studio.teleporter.companion.data.db.CompanionPreferences
import studio.teleporter.companion.data.db.CompanionRepository
import studio.teleporter.companion.worker.UpdateWorkScheduler

class AppContainer(context: Context) {
    val database: CompanionDatabase = CompanionDatabase.open(context)
    val repository: CompanionRepository = CompanionRepository(database.dao())
    val preferences: CompanionPreferences = CompanionPreferences(context)
    val workScheduler: UpdateWorkScheduler = UpdateWorkScheduler(context)
}
