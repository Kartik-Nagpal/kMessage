package com.knagpal.kmessage

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.util.Log
import java.io.File

/**
 * Receives "Share" from other apps (text, pictures, videos, files). It has
 * no screen: it copies what was shared into the app's cache (the grant to
 * read those URIs ends with this activity), leaves it in [Engines.shared]
 * for Dart to collect, and opens kMessage, which asks which chat to send to.
 */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val shared = intent
        Thread {
            val item = runCatching { read(shared) }.onFailure { Log.w(TAG, "share failed", it) }.getOrNull()
            runOnUiThread {
                if (item != null) Engines.shared = item
                startActivity(
                    Intent(this, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                )
                finish()
            }
        }.start()
    }

    private fun read(i: Intent): Map<String, Any>? {
        val uris = when (i.action) {
            Intent.ACTION_SEND -> listOfNotNull(stream(i))
            Intent.ACTION_SEND_MULTIPLE -> streams(i)
            else -> return null
        }
        val dir = File(cacheDir, "shared/${System.currentTimeMillis()}").apply { mkdirs() }
        val paths = uris.take(MAX_ITEMS).mapIndexedNotNull { n, uri -> copy(uri, File(dir, "$n").apply { mkdirs() }) }
        // With a file, the text is usually just its title; keep it only alone.
        val text = if (paths.isEmpty()) i.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString().orEmpty() else ""
        if (paths.isEmpty() && text.isBlank()) return null
        return mapOf("paths" to paths, "text" to text)
    }

    @Suppress("DEPRECATION")
    private fun stream(i: Intent): Uri? = i.getParcelableExtra(Intent.EXTRA_STREAM)

    @Suppress("DEPRECATION")
    private fun streams(i: Intent): List<Uri> = i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()

    /** Copies [uri] into [dir] under its display name; null if unreadable or too large. */
    private fun copy(uri: Uri, dir: File): String? = try {
        var name = "shared"
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst() && !c.isNull(0)) name = c.getString(0)
        }
        name = name.substringAfterLast('/').ifBlank { "shared" }
        if (!name.contains('.')) {
            val ext = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(contentResolver.getType(uri))
            if (ext != null) name = "$name.$ext"
        }
        val out = File(dir, name)
        var total = 0L
        val ok = contentResolver.openInputStream(uri)?.use { input ->
            out.outputStream().use { o ->
                val buf = ByteArray(1 shl 16)
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > MAX_BYTES) return@use false
                    o.write(buf, 0, n)
                }
                true
            }
        } ?: false
        if (ok) out.absolutePath else null.also { out.delete() }
    } catch (e: Exception) {
        Log.w(TAG, "couldn't read a shared item", e)
        null
    }

    private companion object {
        const val TAG = "kmessage-share"
        const val MAX_ITEMS = 20
        const val MAX_BYTES = 100L * 1024 * 1024
    }
}
