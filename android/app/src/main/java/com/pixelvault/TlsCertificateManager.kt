package com.pixelvault

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Calendar
import java.util.Locale
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocketFactory
import javax.security.auth.x500.X500Principal

/**
 * Manages the self-signed TLS identity backed by AndroidKeyStore.
 * Provides an SSLServerSocketFactory and SHA-256 fingerprint for certificate pinning.
 */
object TlsCertificateManager {
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val OLD_KEY_ALIAS = "pixelvault_tls_identity"
    private const val KEY_ALIAS = "pixelvault_tls_identity_v2"

    data class TlsMaterial(
        val socketFactory: SSLServerSocketFactory,
        val sha256FingerprintHex: String,
        val sha256FingerprintColon: String,
    )

    @Synchronized
    fun getOrCreateTlsMaterial(): TlsMaterial {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        if (keyStore.containsAlias(OLD_KEY_ALIAS)) {
            runCatching { keyStore.deleteEntry(OLD_KEY_ALIAS) }
        }
        val existingCert = if (keyStore.containsAlias(KEY_ALIAS)) {
            keyStore.getCertificate(KEY_ALIAS) as? X509Certificate
        } else {
            null
        }
        val validExistingCert = existingCert?.takeIf { candidate ->
            runCatching { candidate.checkValidity() }.isSuccess
        }
        val cert = validExistingCert ?: run {
            if (keyStore.containsAlias(KEY_ALIAS)) {
                runCatching { keyStore.deleteEntry(KEY_ALIAS) }
            }
            generateSelfSignedIdentity()
            keyStore.load(null)
            keyStore.getCertificate(KEY_ALIAS) as X509Certificate
        }

        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
        kmf.init(keyStore, null)

        val sslContext = SSLContext.getInstance("TLS")
        sslContext.init(kmf.keyManagers, null, null)

        val digest = MessageDigest.getInstance("SHA-256").digest(cert.encoded)
        val hex = digest.joinToString("") { "%02x".format(Locale.US, it) }
        val colon = digest.joinToString(":") { "%02X".format(Locale.US, it) }

        return TlsMaterial(
            socketFactory = sslContext.serverSocketFactory,
            sha256FingerprintHex = hex,
            sha256FingerprintColon = colon,
        )
    }

    private fun generateSelfSignedIdentity() {
        val notBefore = Calendar.getInstance().apply {
            add(Calendar.DAY_OF_YEAR, -1)
        }
        val notAfter = Calendar.getInstance().apply {
            add(Calendar.YEAR, 10)
        }

        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_SIGN,
        )
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(
                KeyProperties.DIGEST_NONE,
                KeyProperties.DIGEST_SHA256,
                KeyProperties.DIGEST_SHA384,
                KeyProperties.DIGEST_SHA512,
            )
            .setCertificateSubject(X500Principal("CN=PixelVault, O=PixelVault"))
            .setCertificateSerialNumber(BigInteger.valueOf(System.currentTimeMillis()))
            .setCertificateNotBefore(notBefore.time)
            .setCertificateNotAfter(notAfter.time)
            .build()

        val generator = KeyPairGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_EC,
            KEYSTORE_PROVIDER,
        )
        generator.initialize(spec)
        generator.generateKeyPair()
    }
}
