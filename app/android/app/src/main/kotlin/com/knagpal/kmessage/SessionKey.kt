package com.knagpal.kmessage

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.spec.GCMParameterSpec

/**
 * The key kMessage's session file (the Google sign-in) is encrypted with.
 * The key itself is random bytes kept in session.key, wrapped by an AES key
 * that never leaves the Android Keystore, so a copy of the app's files (a
 * backup, a rooted phone's file manager) can't read the session without
 * this device's Keystore.
 */
object SessionKey {
    private const val ALIAS = "kmessage_session"
    private const val IV_BYTES = 12

    /** The 32-byte key, base64. Throws if the Keystore can't be used right now. */
    fun get(context: Context): String {
        val file = File(context.filesDir, "kmessage/session.key")
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (file.exists() && store.containsAlias(ALIAS)) {
            // A failure here is thrown, never papered over with a new key:
            // that would make the saved session unreadable for good.
            val blob = file.readBytes()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, store.getKey(ALIAS, null), GCMParameterSpec(128, blob, 0, IV_BYTES))
            return encode(cipher.doFinal(blob, IV_BYTES, blob.size - IV_BYTES))
        }
        // First use, or the Keystore entry is gone (then so is the old key).
        if (!store.containsAlias(ALIAS)) {
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                init(
                    KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .setKeySize(256)
                        .build()
                )
                generateKey()
            }
        }
        val key = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, store.getKey(ALIAS, null))
        file.parentFile?.mkdirs()
        val tmp = File(file.path + ".tmp")
        tmp.writeBytes(cipher.iv + cipher.doFinal(key))
        if (!tmp.renameTo(file)) throw IllegalStateException("couldn't save the session key")
        return encode(key)
    }

    private fun encode(key: ByteArray) = Base64.encodeToString(key, Base64.NO_WRAP)
}
