package dev.kmessage.kmessage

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

/**
 * A short foreground service while kMessage catches up after a wake, so the
 * process keeps network access (Doze/standby cut it for background apps).
 * Stops itself after [RUN_MS]; if Android refuses to start it from the
 * background, the wake still runs in the listener's process.
 */
class SyncService : Service() {
    private val handler = Handler(Looper.getMainLooper())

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
        Engines.wake(this)
        handler.removeCallbacksAndMessages(null)
        handler.postDelayed({ finish() }, RUN_MS)
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) = finish()

    private fun finish() {
        handler.removeCallbacksAndMessages(null)
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    companion object {
        private const val CHANNEL = "sync"
        private const val ID = 7
        private const val RUN_MS = 45_000L

        fun start(c: Context) {
            try {
                c.startForegroundService(Intent(c, SyncService::class.java))
            } catch (e: Exception) {
                Engines.wake(c) // background start not allowed: wake directly
            }
        }
    }
}
