package com.pixelvault

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.security.SecureRandom
import java.util.Locale
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * End-to-End Encryption (AES-256-GCM) helper for Zero-Knowledge Relay transfers.
 *
 * Wire format for encrypted chunks (header X-PixelVault-E2EE: 1):
 *   [12-byte random nonce][ciphertext][16-byte GCM authentication tag]
 *   AAD = UTF-8("$transferId|$chunkIndex")
 */
object E2eeCrypto {
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val WRAP_KEY_ALIAS = "pixelvault_e2ee_wrap_aes"
    private const val NONCE_BYTES = 12
    private const val TAG_BITS = 128
    private val secureRandom = SecureRandom()

    fun generateKeyHex(): String {
        val raw = ByteArray(32)
        secureRandom.nextBytes(raw)
        return raw.joinToString("") { "%02x".format(Locale.US, it) }
    }

    fun hexToBytes(hex: String): ByteArray? {
        val clean = hex.trim().lowercase(Locale.US)
        if (clean.length != 64) return null
        return runCatching {
            ByteArray(32) { i ->
                clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
        }.getOrNull()
    }

    fun encryptChunk(
        keyHex: String,
        transferId: String,
        chunkIndex: Int,
        plaintext: ByteArray,
    ): ByteArray {
        val keyBytes = hexToBytes(keyHex) ?: throw IllegalArgumentException("Invalid E2EE key")
        val nonce = ByteArray(NONCE_BYTES)
        secureRandom.nextBytes(nonce)

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(keyBytes, "AES"), GCMParameterSpec(TAG_BITS, nonce))
        cipher.updateAAD("$transferId|$chunkIndex".toByteArray(Charsets.UTF_8))
        val ciphertext = cipher.doFinal(plaintext)

        val out = ByteArray(NONCE_BYTES + ciphertext.size)
        System.arraycopy(nonce, 0, out, 0, NONCE_BYTES)
        System.arraycopy(ciphertext, 0, out, NONCE_BYTES, ciphertext.size)
        return out
    }

    fun decryptChunk(
        keyHex: String,
        transferId: String,
        chunkIndex: Int,
        payload: ByteArray,
    ): ByteArray {
        val keyBytes = hexToBytes(keyHex) ?: throw IllegalArgumentException("Invalid E2EE key")
        if (payload.size < NONCE_BYTES + 16) {
            throw IllegalArgumentException("Encrypted chunk payload too short")
        }
        val nonce = payload.copyOfRange(0, NONCE_BYTES)
        val ciphertext = payload.copyOfRange(NONCE_BYTES, payload.size)

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(keyBytes, "AES"), GCMParameterSpec(TAG_BITS, nonce))
        cipher.updateAAD("$transferId|$chunkIndex".toByteArray(Charsets.UTF_8))
        return cipher.doFinal(ciphertext)
    }

    @Synchronized
    private fun getOrCreateWrapKey(): SecretKey {
        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        (ks.getKey(WRAP_KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            WRAP_KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGen.init(spec)
        return keyGen.generateKey()
    }

    fun wrapKeyForStorage(keyHex: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateWrapKey())
        val iv = Base64.encodeToString(cipher.iv, Base64.NO_WRAP)
        val ct = Base64.encodeToString(cipher.doFinal(keyHex.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
        return "$iv:$ct"
    }

    fun unwrapKeyFromStorage(encoded: String?): String? {
        if (encoded.isNullOrBlank()) return null
        val parts = encoded.split(':')
        if (parts.size != 2) return null
        return runCatching {
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val ct = Base64.decode(parts[1], Base64.NO_WRAP)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateWrapKey(), GCMParameterSpec(TAG_BITS, iv))
            String(cipher.doFinal(ct), Charsets.UTF_8)
        }.getOrNull()
    }
}
