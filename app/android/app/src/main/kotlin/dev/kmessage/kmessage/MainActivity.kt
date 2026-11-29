package dev.kmessage.kmessage

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingSignIn: MethodChannel.Result? = null

    // Attach to the process-wide engine (see Engines) and keep it running
    // when the activity closes, so background wake-ups reuse it.
    override fun onCreate(savedInstanceState: Bundle?) {
        // A notification tapped after the activity closed: the engine lives on
        // but the plugin only reports taps on a running activity (onNewIntent),
        // so keep the chat for Dart to collect when it resumes.
        val fromHistory = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (savedInstanceState == null && !fromHistory && intent.action == "SELECT_NOTIFICATION") {
            Engines.tappedChat = intent.getStringExtra("payload")
            intent.action = Intent.ACTION_MAIN // handled: not again on a recreate
        }
        super.onCreate(savedInstanceState)
    }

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
