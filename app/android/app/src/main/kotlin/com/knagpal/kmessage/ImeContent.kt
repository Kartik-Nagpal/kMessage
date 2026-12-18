package com.knagpal.kmessage

import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.util.Log
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.InputContentInfo
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.android.KeyboardManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.editing.TextInputPlugin
import java.io.File

/**
 * Pictures from the keyboard (its clipboard, GIFs, stickers), taken natively.
 *
 * Flutter's own handling reads the whole picture on the main thread and
 * sends it to Dart as a JSON list of numbers. For a 5 MB photo that takes
 * about 3 seconds, and the keyboard gives up after 2: Samsung's then says
 * "Can't add images…" although the picture arrives a moment later.
 *
 * So the keyboard's commitContent is answered at once here, the picture is
 * copied to a file in the background, and Dart gets the file's path.
 * Flutter gives no hook for this: [install] swaps the view's text input
 * plugin (a private field) for this subclass, whose input connection is
 * wrapped. If that ever stops working with a new Flutter, Flutter's own
 * (slow) handling stays in place.
 */
internal class ImeContentPlugin(
    view: FlutterView,
    engine: FlutterEngine,
    private val onContent: (InputContentInfo, Int) -> Boolean,
) : TextInputPlugin(
    view,
    engine.textInputChannel,
    engine.scribeChannel,
    engine.platformViewsController,
    engine.platformViewsController2,
) {
    override fun createInputConnection(view: View, keyboardManager: KeyboardManager, outAttrs: EditorInfo): InputConnection? {
        val ic = super.createInputConnection(view, keyboardManager, outAttrs) ?: return null
        return object : InputConnectionWrapper(ic, false) {
            override fun commitContent(info: InputContentInfo, flags: Int, opts: Bundle?): Boolean =
                onContent(info, flags) || super.commitContent(info, flags, opts)
        }
    }

    companion object {
        private const val TAG = "kmessage-ime"

        /** Puts an [ImeContentPlugin] into [view], which must be attached to [engine]. */
        fun install(view: FlutterView, engine: FlutterEngine, onContent: (InputContentInfo, Int) -> Boolean) {
            try {
                val field = FlutterView::class.java.getDeclaredField("textInputPlugin").apply { isAccessible = true }
                val old = field.get(view) as? TextInputPlugin ?: return
                if (old is ImeContentPlugin) return
                old.destroy() // releases the text input channel for the new one
                field.set(view, ImeContentPlugin(view, engine, onContent))
            } catch (e: Throwable) {
                Log.w(TAG, "keyboard images stay with Flutter's handling", e)
            }
        }
    }
}

internal const val MAX_COPY_BYTES = 100L * 1024 * 1024

/** Copies [uri] into [dir] under its display name; null if unreadable or too large. */
internal fun copyUri(context: Context, uri: Uri, dir: File): String? = try {
    var name = "shared"
    context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
        if (c.moveToFirst() && !c.isNull(0)) name = c.getString(0)
    }
    name = name.substringAfterLast('/').ifBlank { "shared" }
    if (!name.contains('.')) {
        val ext = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(context.contentResolver.getType(uri))
        if (ext != null) name = "$name.$ext"
    }
    val out = File(dir, name)
    var total = 0L
    val ok = context.contentResolver.openInputStream(uri)?.use { input ->
        out.outputStream().use { o ->
            val buf = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                total += n
                if (total > MAX_COPY_BYTES) return@use false
                o.write(buf, 0, n)
            }
            true
        }
    } ?: false
    if (ok) out.absolutePath else null.also { out.delete() }
} catch (e: Exception) {
    Log.w("kmessage-share", "couldn't read a shared item", e)
    null
}
