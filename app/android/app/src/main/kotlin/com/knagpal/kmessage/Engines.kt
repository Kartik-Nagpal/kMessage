package com.knagpal.kmessage

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.BatteryManager
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * The one Flutter engine (one Dart isolate, one AppState) for the process.
 * The activity attaches to it and the background wake-up reuses it, so only
 * one Dart consumer ever reads the Go core's event queue.
 */
object Engines {
    private const val ID = "main"
    private var wakeChannel: MethodChannel? = null

    /** Dart's `kmessage/android` channel, for the few calls made from this side. */
    var androidChannel: MethodChannel? = null
        private set

    /** A notification's chat, tapped while no activity was alive (see MainActivity). */
    @Volatile var tappedChat: String? = null

    /** Shared into kMessage from another app: {"paths": [...], "text": "..."} (see ShareActivity). */
    @Volatile var shared: Map<String, Any>? = null

    fun get(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(ID)?.let { return it }
        val app = context.applicationContext
        val engine = FlutterEngine(app) // registers plugins
        val messenger = engine.dartExecutor.binaryMessenger
        wakeChannel = MethodChannel(messenger, "kmessage/wake").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    // Dart caught up after a wake: Google's notifications can go.
                    "drained" -> GmListener.dismissPending()
                    // The catch-up is over, whether it worked or not.
                    "syncDone" -> SyncService.stop()
                }
                result.success(null)
            }
        }
        MethodChannel(messenger, "kmessage/device").setMethodCallHandler { call, result ->
            if (call.method != "state") return@setMethodCallHandler result.notImplemented()
            val cm = app.getSystemService(ConnectivityManager::class.java)
            val caps = cm?.getNetworkCapabilities(cm.activeNetwork)
            val battery = app.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            result.success(
                mapOf(
                    "unmetered" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true),
                    "charging" to ((battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0),
                )
            )
        }
        MethodChannel(messenger, "kmessage/update").setMethodCallHandler { call, result ->
            if (call.method != "install") return@setMethodCallHandler result.notImplemented()
            val path = call.argument<String>("path") ?: ""
            // Copying the file to the installer takes a moment: off the main thread.
            Thread {
                val why = Updater.install(app, path)
                Handler(Looper.getMainLooper()).post { result.success(why) }
            }.start()
        }
        androidChannel = MethodChannel(messenger, "kmessage/android")
        androidChannel!!.setMethodCallHandler { call, result ->
            fun open(intent: Intent) {
                app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            when (call.method) {
                "listenerEnabled" -> result.success(GmListener.isEnabled(app))
                // The session file's key, unwrapped by the Android Keystore.
                "sessionKey" -> try {
                    result.success(SessionKey.get(app))
                } catch (e: Exception) {
                    Log.w("kmessage-session", "session key unavailable", e)
                    result.error("keystore", e.message, null)
                }
                "openListenerSettings" -> {
                    open(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)); result.success(null)
                }
                "openGoogleMessagesNotifications" -> {
                    open(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, GmListener.GM))
                    result.success(null)
                }
                "openBatterySettings" -> {
                    open(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${app.packageName}")))
                    result.success(null)
                }
                // A notification action (Reply / Mark as Read): stay online while it runs.
                "takeTappedChat" -> {
                    result.success(tappedChat); tappedChat = null
                }
                "takeShared" -> {
                    result.success(shared); shared = null
                }
                "startSync" -> {
                    SyncService.start(app); result.success(null)
                }
                // A still for a video bubble (Google Messages sends none for videos).
                "videoFrame" -> {
                    val src = call.argument<String>("src")!!
                    val dst = call.argument<String>("dst")!!
                    Thread {
                        val ok = videoFrame(src, dst)
                        Handler(Looper.getMainLooper()).post { result.success(ok) }
                    }.start()
                }
                "getHideGoogle" -> result.success(Prefs.hideGoogle(app))
                "setHideGoogle" -> {
                    Prefs.setHideGoogle(app, call.arguments == true); result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ID, engine)
        return engine
    }

    /** Starts the engine if needed and tells Dart to catch up. */
    fun wake(context: Context) {
        get(context)
        wakeChannel?.invokeMethod("wake", null)
    }
}

object Prefs {
    private fun p(c: Context) = c.getSharedPreferences("kmessage", Context.MODE_PRIVATE)
    fun hideGoogle(c: Context) = p(c).getBoolean("hide_google", true)
    fun setHideGoogle(c: Context, v: Boolean) = p(c).edit().putBoolean("hide_google", v).apply()
}

/** Writes a JPEG (at most 520 px wide) of a frame near the start of [src] to [dst]. */
internal fun videoFrame(src: String, dst: String): Boolean = try {
    val r = MediaMetadataRetriever()
    try {
        r.setDataSource(src)
        val frame = r.getFrameAtTime(500_000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC) ?: r.frameAtTime
        if (frame == null) {
            false
        } else {
            val still = if (frame.width > 520) {
                Bitmap.createScaledBitmap(frame, 520, (frame.height * 520 / frame.width).coerceAtLeast(1), true)
            } else {
                frame
            }
            java.io.FileOutputStream(dst).use { still.compress(Bitmap.CompressFormat.JPEG, 85, it) }
        }
    } finally {
        r.release()
    }
} catch (e: Exception) {
    false
}
