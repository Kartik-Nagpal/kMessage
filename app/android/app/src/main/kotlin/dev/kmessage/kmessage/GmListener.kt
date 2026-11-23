package dev.kmessage.kmessage

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import java.io.File

/**
 * Background delivery without push: Google Messages already gets woken by
 * Google's push, so each of its message notifications wakes kMessage to
 * reconnect and fetch. Its notification is dismissed only after kMessage has
 * caught up (Dart calls "drained"), so a failed fetch never loses a message.
 * Nothing in the notification is read beyond its package and category.
 */
class GmListener : NotificationListenerService() {
    override fun onListenerConnected() {
        instance = this
        // Android keeps an enabled listener's process running, so start
        // kMessage here (after a reboot or update) and keep its live
        // connection; Google Messages' notifications then only cover gaps.
        if (paired()) Engines.get(this)
    }

    private fun paired() = File(filesDir, "kmessage/session.json").exists()

    override fun onListenerDisconnected() {
        if (instance === this) instance = null
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        if (sbn.packageName != GM || sbn.isOngoing) return
        if (!paired()) return
        val n = sbn.notification
        val summary = (n.flags and Notification.FLAG_GROUP_SUMMARY) != 0
        // Diagnostics only: category and flags, never content.
        Log.d(TAG, "google messages notification: category=${n.category} summary=$summary")
        if (n.category != Notification.CATEGORY_MESSAGE && !summary) return
        if (Prefs.hideGoogle(this)) synchronized(pending) { pending.add(sbn.key) }
        if (!summary) {
            Log.d(TAG, "waking kMessage")
            SyncService.start(this)
        }
    }

    companion object {
        const val GM = "com.google.android.apps.messaging"
        private const val TAG = "kmessage-listener"
        @Volatile private var instance: GmListener? = null
        private val pending = mutableSetOf<String>()

        fun dismissPending() {
            val l = instance ?: return
            val keys = synchronized(pending) { pending.toList().also { pending.clear() } }
            for (k in keys) runCatching { l.cancelNotification(k) }
        }

        fun isEnabled(c: Context): Boolean {
            val flat = Settings.Secure.getString(c.contentResolver, "enabled_notification_listeners") ?: return false
            val me = ComponentName(c, GmListener::class.java)
            return flat.split(':').any { ComponentName.unflattenFromString(it) == me }
        }
    }
}
