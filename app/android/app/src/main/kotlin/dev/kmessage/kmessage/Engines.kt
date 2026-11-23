package dev.kmessage.kmessage

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.BatteryManager
import android.provider.Settings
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
        MethodChannel(messenger, "kmessage/android").setMethodCallHandler { call, result ->
            fun open(intent: Intent) {
                app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            when (call.method) {
                "listenerEnabled" -> result.success(GmListener.isEnabled(app))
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
