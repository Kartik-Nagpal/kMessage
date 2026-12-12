package com.knagpal.kmessage

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.content.pm.SigningInfo
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import java.io.File

/**
 * Installs an update the engine has downloaded and verified (its signature
 * and hash were checked against the signed release manifest). The file is
 * handed to the system's installer, which replaces the app.
 *
 * The first time, Android asks the user to allow kMessage to install apps.
 * After that an update needs one confirmation, or none where the system
 * allows an app to update itself without one (Android 12 and later, with
 * the UPDATE_PACKAGES_WITHOUT_USER_ACTION permission); if it does ask,
 * [UpdateReceiver] shows its dialog.
 */
object Updater {
    private const val TAG = "kmessage-update"
    const val ACTION = "com.knagpal.kmessage.UPDATE_STATUS"

    /** Returns "" when the install is under way, else why it isn't (for the user). */
    fun install(context: Context, path: String): String {
        val file = File(path)
        if (!file.isFile) return "The downloaded update is missing."
        val pm = context.packageManager
        // The system refuses anything but a newer build of this app signed
        // with the same key. Checked here as well, where it can be read, so
        // a wrong file is never even offered to it.
        @Suppress("DEPRECATION")
        val incoming = pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNING_CERTIFICATES)
            ?: return "The downloaded update isn’t a valid app."
        if (incoming.packageName != context.packageName) return "The downloaded update is for a different app."
        @Suppress("DEPRECATION")
        val mine = pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        if (incoming.longVersionCode <= mine.longVersionCode) return "The downloaded update isn’t newer than this version."
        if (!sameSigner(incoming.signingInfo, mine.signingInfo)) return "The downloaded update isn’t signed by kMessage’s developer."

        if (!pm.canRequestPackageInstalls()) {
            // One-time: "allow kMessage to install apps".
            runCatching {
                context.startActivity(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}"))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            }
            return "Allow kMessage to install updates, then choose Restart to update again."
        }
        return try {
            val installer = pm.packageInstaller
            val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
                setAppPackageName(context.packageName)
                if (Build.VERSION.SDK_INT >= 31) {
                    setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
                }
            }
            val id = installer.createSession(params)
            installer.openSession(id).use { session ->
                session.openWrite("kmessage.apk", 0, file.length()).use { out ->
                    file.inputStream().use { it.copyTo(out) }
                    session.fsync(out)
                }
                val status = Intent(context, UpdateReceiver::class.java).setAction(ACTION)
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                    (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                // Remembered so the new version can say it is ready: Android
                // closes the app to replace it and doesn't open it again.
                prefs(context).edit().putLong(PENDING, mine.longVersionCode).commit()
                session.commit(PendingIntent.getBroadcast(context, id, status, flags).intentSender)
            }
            ""
        } catch (e: Exception) {
            Log.w(TAG, "install failed", e)
            "The update couldn’t be installed (${e.message})."
        }
    }

    private const val PENDING = "update_pending"
    private const val CHANNEL = "updates"
    private const val NOTE = 0x6b6d75

    private fun prefs(context: Context) = context.getSharedPreferences("kmessage_update", Context.MODE_PRIVATE)

    /**
     * Nothing to announce: the update didn't happen, or the user has the
     * app open and can see for themselves.
     */
    fun forget(context: Context) {
        prefs(context).edit().remove(PENDING).apply()
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(NOTE)
    }

    /**
     * Called whenever the app's process comes up without a window (the
     * "package replaced" broadcast, the notification listener starting).
     * If this is the first start after an update made from inside
     * kMessage, posts "kMessage was updated", which opens the app: Android
     * closes the app to replace it, and an app may not open its own window
     * from the background. The broadcast alone isn't enough: on a Galaxy
     * Fold5 (Android 17) it was dropped when the system stopped the app a
     * second time during the replacement.
     */
    fun announce(context: Context) {
        val p = prefs(context)
        val from = runCatching { p.getLong(PENDING, -1) }.getOrDefault(-1)
        if (from < 0) return
        @Suppress("DEPRECATION")
        val now = context.packageManager.getPackageInfo(context.packageName, 0).longVersionCode
        if (now <= from) return // not replaced (yet); a failure clears the mark
        p.edit().remove(PENDING).apply()
        val open = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL, "Updates", NotificationManager.IMPORTANCE_DEFAULT)
            )
            Notification.Builder(context, CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        val n = builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("kMessage was updated")
            .setContentText("Tap to open.")
            .setAutoCancel(true)
            .setContentIntent(
                PendingIntent.getActivity(
                    context, 0, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                )
            )
            .build()
        runCatching { nm.notify(NOTE, n) }
    }

    /**
     * Whether the two were signed with the same key. Where the downloaded
     * file's signature can't be read (some Android versions don't report it
     * for a file), the system's own check still stands: it never replaces
     * an app with one signed by another key.
     */
    private fun sameSigner(incoming: SigningInfo?, mine: SigningInfo?): Boolean {
        if (incoming == null || mine == null) return true
        val a = (incoming.apkContentsSigners ?: return true).map { it.toCharsString() }.toSet()
        val b = (mine.apkContentsSigners ?: return true).map { it.toCharsString() }.toSet()
        return a.isEmpty() || a.intersect(b).isNotEmpty()
    }
}

/** Hears how an update went; shows the system's confirmation when it wants one. */
class UpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            Updater.announce(context)
            return
        }
        if (intent.action != Updater.ACTION) return
        when (val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: return
                runCatching { context.startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
            }
            PackageInstaller.STATUS_SUCCESS -> Updater.announce(context)
            else -> {
                Updater.forget(context)
                Log.w(
                    "kmessage-update",
                    "update not installed: status=$status ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}"
                )
            }
        }
    }
}
