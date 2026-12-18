package com.knagpal.kmessage

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log

/**
 * A short foreground service while kMessage catches up after a wake, so the
 * process keeps network access (Doze/standby cut it for background apps).
 * Dart ends it when the catch-up is done ("syncDone", see Engines). As a
 * fallback it stops itself [RUN_MS] after the latest wake, and at the latest
 * [MAX_MS] after the first one, however many more notifications arrive. If
 * Android refuses to start it from the background, the wake still runs in
 * the listener's process.
 */
class SyncService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private var firstStart = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL, "Background sync", NotificationManager.IMPORTANCE_MIN).apply { setShowBadge(false) }
        )
        val n = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Checking for new messages")
            .setOngoing(true)
            .build()
        runCatching {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE)
            } else {
                startForeground(ID, n)
            }
        }
        // Arm the stop before anything that can throw.
        val now = SystemClock.elapsedRealtime()
        if (firstStart == 0L) firstStart = now
        instance = this
        handler.removeCallbacksAndMessages(null)
        handler.postDelayed({ finish() }, minOf(RUN_MS, firstStart + MAX_MS - now).coerceAtLeast(0))
        try {
            Engines.wake(this)
        } catch (e: Throwable) {
            Log.w(TAG, "wake failed", e)
            finish()
        }
        return START_NOT_STICKY
    }

    // Android's own limit for short services: API 34 calls the first, 35+ the second.
    override fun onTimeout(startId: Int) = finish()

    override fun onTimeout(startId: Int, fgsType: Int) = finish()

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun finish() {
        handler.removeCallbacksAndMessages(null)
        if (instance === this) instance = null
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
    }

    companion object {
        private const val CHANNEL = "sync"
        private const val ID = 7
        private const val RUN_MS = 30_000L
        private const val MAX_MS = 90_000L
        private const val TAG = "kmessage-listener"
        @Volatile private var instance: SyncService? = null

        /** The catch-up finished (or failed): the notification can go. */
        fun stop() {
            val s = instance ?: return
            Handler(Looper.getMainLooper()).post { s.finish() }
        }

        fun start(c: Context) {
            try {
                c.startForegroundService(Intent(c, SyncService::class.java))
            } catch (e: Exception) {
                Engines.wake(c) // background start not allowed: wake directly
            }
        }
    }
}
