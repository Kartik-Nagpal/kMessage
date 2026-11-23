package dev.kmessage.kmessage

import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingSignIn: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "kmessage/signin").setMethodCallHandler { call, result ->
            if (call.method != "signIn") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            pendingSignIn?.success(null)
            pendingSignIn = result
            @Suppress("DEPRECATION")
            startActivityForResult(Intent(this, SignInActivity::class.java), SIGN_IN)
        }
        // Wi-Fi (unmetered) + charging, for when history may download.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "kmessage/device").setMethodCallHandler { call, result ->
            if (call.method != "state") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val cm = getSystemService(ConnectivityManager::class.java)
            val caps = cm?.getNetworkCapabilities(cm.activeNetwork)
            val unmetered = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true
            val battery = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val charging = (battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0
            result.success(mapOf("unmetered" to unmetered, "charging" to charging))
        }
    }

    @Deprecated("startActivityForResult is enough for one in-app screen")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != SIGN_IN) return
        pendingSignIn?.success(if (resultCode == RESULT_OK) data?.getStringExtra(SignInActivity.COOKIES) else null)
        pendingSignIn = null
    }

    private companion object {
        const val SIGN_IN = 4201
    }
}
