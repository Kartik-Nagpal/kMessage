package dev.kmessage.kmessage

import android.content.Context
import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingSignIn: MethodChannel.Result? = null

    // Attach to the process-wide engine (see Engines) and keep it running
    // when the activity closes, so background wake-ups reuse it.
    override fun provideFlutterEngine(context: Context): FlutterEngine = Engines.get(context)

    override fun shouldDestroyEngineWithHost() = false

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
