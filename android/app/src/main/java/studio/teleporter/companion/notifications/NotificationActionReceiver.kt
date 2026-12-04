package studio.teleporter.companion.notifications

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import studio.teleporter.companion.TeleporterApplication

class NotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val app = context.applicationContext as? TeleporterApplication ?: return
        when (intent.action) {
            ACTION_DISMISS -> app.container.notificationManager.cancel()
            ACTION_CHECK_AGAIN -> app.container.workScheduler.enqueueImmediateCheck(wifiOnly = false)
        }
    }

    companion object {
        const val ACTION_DISMISS = "studio.teleporter.companion.action.DISMISS_UPDATES"
        const val ACTION_CHECK_AGAIN = "studio.teleporter.companion.action.CHECK_AGAIN"
    }
}
