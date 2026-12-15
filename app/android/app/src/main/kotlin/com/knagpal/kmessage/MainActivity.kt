package com.knagpal.kmessage

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputContentInfo
import io.flutter.embedding.android.FlutterView
import java.io.File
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
        takeKeyboardImages()
    }

    // Keyboard pictures bypass Flutter's slow path (see ImeContentPlugin).
    // The view makes a new text input plugin each time it attaches to the
    // engine, so swap it then, and now if it already has.
    private fun takeKeyboardImages() {
        val view = findViewById<FlutterView>(FLUTTER_VIEW_ID) ?: return
        fun install() = flutterEngine?.let { ImeContentPlugin.install(view, it, ::onKeyboardContent) }
        view.addFlutterEngineAttachmentListener(object : FlutterView.FlutterEngineAttachmentListener {
            override fun onFlutterEngineAttachedToFlutterView(engine: FlutterEngine) {
                install()
            }

            override fun onFlutterEngineDetachedFromFlutterView() {}
        })
        if (view.isAttachedToFlutterEngine) install()
    }

    /** Answers the keyboard at once; the copy runs in the background and Dart gets the file. */
    private fun onKeyboardContent(info: InputContentInfo, flags: Int): Boolean {
        val channel = Engines.androidChannel ?: return false
        val mime = info.description.takeIf { it.mimeTypeCount > 0 }?.getMimeType(0) ?: return false
        if (flags and InputConnection.INPUT_CONTENT_GRANT_READ_URI_PERMISSION != 0) {
            try {
                info.requestPermission()
            } catch (e: Exception) {
                return false
            }
        }
        Thread {
            val dir = File(cacheDir, "keyboard/${System.nanoTime()}").apply { mkdirs() }
            val path = copyUri(this, info.contentUri, dir)
            runCatching { info.releasePermission() }
            if (path == null) Log.w("kmessage-ime", "couldn't read the keyboard's $mime")
            // A null path tells Dart to say so.
            runOnUiThread { channel.invokeMethod("contentInserted", mapOf("path" to path, "mime" to mime)) }
        }.start()
        return true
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

    // The user is looking at the app, so "kMessage was updated" has nothing
    // to say. Waits a moment: right after an update the system can start
    // this activity and stop it again at once.
    private val seen = Handler(Looper.getMainLooper())
    private val forgetUpdate = Runnable { Updater.forget(this) }

    override fun onResume() {
        super.onResume()
        seen.postDelayed(forgetUpdate, 2000)
    }

    override fun onPause() {
        seen.removeCallbacks(forgetUpdate)
        super.onPause()
    }
}
