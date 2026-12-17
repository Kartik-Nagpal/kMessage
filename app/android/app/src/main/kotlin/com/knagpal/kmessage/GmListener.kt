package com.knagpal.kmessage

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
 * Each pending notification gets a number when posted; Dart takes the current
 * number ("pendingMark") before it fetches and dismisses only up to it, so one
 * posted during the fetch waits for the next catch-up.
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

    /**
     * Paired, and not signed out by Google since (Dart keeps "needs_reauth"
     * while it is): signed out, kMessage can't fetch anything, so waking it
     * for every message would only run the sync service for nothing.
     */
    private fun paired() = File(filesDir, "kmessage/session.json").exists() &&
        !File(filesDir, "kmessage/needs_reauth").exists()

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
        if (Prefs.hideGoogle(this)) synchronized(pending) { pending[sbn.key] = ++seq }
        if (!summary) {
            Log.d(TAG, "waking kMessage")
            SyncService.start(this)
        }
    }

    /**
     * Google Messages took its own notification down: the chat was read on
     * the phone. Let kMessage refresh, so its notification for that chat
     * goes too. (Not when we dismissed it, or the user swiped it away.)
     */
    override fun onNotificationRemoved(sbn: StatusBarNotification, rankingMap: RankingMap?, reason: Int) {
        if (sbn.packageName != GM || sbn.isOngoing) return
        synchronized(pending) { pending.remove(sbn.key) }
        if (reason != REASON_APP_CANCEL && reason != REASON_APP_CANCEL_ALL) return
        if (sbn.notification.category != Notification.CATEGORY_MESSAGE || !paired()) return
        Log.d(TAG, "google messages cleared a notification: refreshing")
        runCatching { Engines.wake(this) }
    }

    companion object {
        const val GM = "com.google.android.apps.messaging"
        private const val TAG = "kmessage-listener"
        @Volatile private var instance: GmListener? = null
        /** Notification key → its number, from [seq]. */
        private val pending = mutableMapOf<String, Long>()
        private var seq = 0L

        /** The newest pending notification's number, taken before a catch-up fetches. */
        fun pendingMark(): Long = synchronized(pending) { seq }

        /** Dismisses the notifications posted up to [upTo]: those the catch-up covered. */
        fun dismissPending(upTo: Long) {
            val l = instance ?: return
            val keys = synchronized(pending) {
                val done = pending.filterValues { it <= upTo }.keys.toList()
                done.forEach { pending.remove(it) }
                done
            }
            for (k in keys) runCatching { l.cancelNotification(k) }
        }

        fun isEnabled(c: Context): Boolean {
            val flat = Settings.Secure.getString(c.contentResolver, "enabled_notification_listeners") ?: return false
            val me = ComponentName(c, GmListener::class.java)
            return flat.split(':').any { ComponentName.unflattenFromString(it) == me }
        }
    }
}
