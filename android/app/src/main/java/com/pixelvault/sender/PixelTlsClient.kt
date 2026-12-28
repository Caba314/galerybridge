package com.pixelvault.sender

import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

data class HealthResponse(
    val status: String,
    val pixelId: String,
    val alias: String?,
    val freeBytes: Long,
    val port: Int?,
    val lanIp: String?,
    val tailscaleIp: String?,
    val monthlyUsedBytes: Long = 0L,
    val monthlyLimitBytes: Long = com.pixelvault.MonthlyTransferQuota.MONTHLY_LIMIT_BYTES,
    val retentionDays: Int = 2,
)

data class PairResponse(
    val deviceId: String,
    val accessToken: String,
    val pixelId: String,
    val folderName: String?,
    val port: Int?,
    val lanIp: String?,
    val tailscaleIp: String?,
    val e2eeKey: String? = null,
    val relayUrl: String? = null,
)

data class BeginTransferResponse(
    val transferId: String,
    val chunkBytes: Int,
    val alreadyReceived: Boolean,
    val receivedChunks: Set<Int>,
    val targetFolder: String?,
)

data class TransferStatusResponse(
    val transferId: String,
    val state: String,
    val sha256: String?,
)

object PixelTlsClient {

    @Volatile
    var preferredLocalWifiNetwork: android.net.Network? = null

    data class HealthProbeResult(
        val health: HealthResponse,
        val fingerprintHex: String,
    )

    fun probeHealthAndFingerprint(host: String, port: Int, timeoutMs: Int = 5000): HealthProbeResult {
        var capturedFingerprint: String? = null
        val trustAllCapture = arrayOf<TrustManager>(object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                val leaf = chain?.firstOrNull() ?: throw CertificateException("No server certificate")
                capturedFingerprint = sha256Hex(leaf.encoded)
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        })
        val sslContext = SSLContext.getInstance("TLS").apply {
            init(null, trustAllCapture, SecureRandom())
        }
        val conn = openPinnedConnection(
            host = host,
            port = port,
            path = "/v1/health",
            method = "GET",
            sslContext = sslContext,
            connectTimeoutMs = timeoutMs,
            readTimeoutMs = timeoutMs.coerceAtLeast(10_000),
        )
        try {
            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) {
                throw IllegalStateException("HTTP $code: $body")
            }
            val fp = capturedFingerprint ?: throw CertificateException("No se pudo leer certificado TLS")
            val json = JSONObject(body)
            return HealthProbeResult(
                health = parseHealth(json),
                fingerprintHex = fp,
            )
        } finally {
            conn.disconnect()
        }
    }

    fun getHealth(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        timeoutMs: Int = 4000,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
    ): HealthResponse {
        val conn = openApiConnection(
            host = host,
            port = port,
            path = "/v1/health",
            method = "GET",
            expectedFingerprintHex = expectedFingerprintHex,
            connectTimeoutMs = timeoutMs,
            readTimeoutMs = timeoutMs.coerceAtLeast(10_000),
            relayBaseUrl = relayBaseUrl,
            pixelId = pixelId,
        )
        try {
            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) throw IllegalStateException("HTTP $code: $body")
            return parseHealth(JSONObject(body))
        } finally {
            conn.disconnect()
        }
    }

    fun pair(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        pairingCode: String,
        deviceName: String,
    ): PairResponse {
        val conn = openConnection(host, port, "/v1/pair", "POST", expectedFingerprintHex, 12_000, 15_000)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            val req = JSONObject()
                .put("pairingCode", pairingCode)
                .put("deviceName", deviceName)
                .toString()
                .toByteArray(Charsets.UTF_8)
            conn.setFixedLengthStreamingMode(req.size)
            conn.outputStream.use { it.write(req) }

            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) {
                val msg = runCatching {
                    val errJson = JSONObject(body)
                    errJson.optString("message").ifBlank { errJson.optString("error") }
                }.getOrNull().orEmpty()
                throw IllegalStateException(msg.ifBlank { "Error al emparejar (HTTP $code)" })
            }
            val j = JSONObject(body)
            return PairResponse(
                deviceId = j.getString("deviceId"),
                accessToken = j.getString("accessToken"),
                pixelId = j.getString("pixelId"),
                folderName = j.optString("folderName", "").ifBlank { null },
                port = j.optInt("port", 0).takeIf { it > 0 },
                lanIp = j.optString("lanIp", "").ifBlank { null },
                tailscaleIp = j.optString("tailscaleIp", "").ifBlank { null },
                e2eeKey = j.optString("e2eeKey", "").ifBlank { null },
                relayUrl = j.optString("relayUrl", "").ifBlank { null },
            )
        } finally {
            conn.disconnect()
        }
    }

    fun beginTransfer(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        accessToken: String,
        assetId: String,
        filename: String,
        mimeType: String,
        byteCount: Long,
        createdAtIso: String,
        sha256: String,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
    ): BeginTransferResponse {
        val conn = openApiConnection(
            host = host,
            port = port,
            path = "/v1/transfers",
            method = "POST",
            expectedFingerprintHex = expectedFingerprintHex,
            connectTimeoutMs = 15_000,
            readTimeoutMs = 20_000,
            relayBaseUrl = relayBaseUrl,
            pixelId = pixelId,
        )
        try {
            conn.setRequestProperty("Authorization", "Bearer $accessToken")
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            val payload = JSONObject()
                .put("assetId", assetId)
                .put("filename", filename)
                .put("mimeType", mimeType)
                .put("byteCount", byteCount)
                .put("createdAt", createdAtIso)
                .put("sha256", sha256)
                .toString()
                .toByteArray(Charsets.UTF_8)
            conn.setFixedLengthStreamingMode(payload.size)
            conn.outputStream.use { it.write(payload) }

            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) {
                throw IllegalStateException("Error iniciando envío (HTTP $code): $body")
            }
            val j = JSONObject(body)
            val arr = j.optJSONArray("receivedChunks")
            val received = HashSet<Int>()
            if (arr != null) {
                for (i in 0 until arr.length()) {
                    received.add(arr.optInt(i))
                }
            }
            return BeginTransferResponse(
                transferId = j.getString("transferId"),
                chunkBytes = j.optInt("chunkBytes", 4 * 1024 * 1024).coerceAtLeast(65536),
                alreadyReceived = j.optBoolean("alreadyReceived", false),
                receivedChunks = received,
                targetFolder = j.optString("targetFolder", "").ifBlank { null },
            )
        } finally {
            conn.disconnect()
        }
    }

    fun putChunk(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        accessToken: String,
        transferId: String,
        chunkIndex: Int,
        bytes: ByteArray,
        length: Int,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
        e2eeKeyHex: String? = null,
    ) {
        val path = "/v1/transfers/$transferId/chunks/$chunkIndex"
        val conn = openApiConnection(
            host = host,
            port = port,
            path = path,
            method = "PUT",
            expectedFingerprintHex = expectedFingerprintHex,
            connectTimeoutMs = 30_000,
            readTimeoutMs = 60_000,
            relayBaseUrl = relayBaseUrl,
            pixelId = pixelId,
        )
        try {
            conn.setRequestProperty("Authorization", "Bearer $accessToken")
            conn.setRequestProperty("Content-Type", "application/octet-stream")
            val useE2ee = !e2eeKeyHex.isNullOrBlank()
            val payloadBytes: ByteArray
            val payloadLength: Int
            if (useE2ee) {
                val plain = if (length == bytes.size) bytes else bytes.copyOf(length)
                payloadBytes = com.pixelvault.E2eeCrypto.encryptChunk(e2eeKeyHex!!, transferId, chunkIndex, plain)
                payloadLength = payloadBytes.size
                conn.setRequestProperty("X-PixelVault-E2EE", "1")
            } else {
                payloadBytes = bytes
                payloadLength = length
            }
            conn.doOutput = true
            conn.setFixedLengthStreamingMode(payloadLength)
            conn.outputStream.use { it.write(payloadBytes, 0, payloadLength) }

            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) {
                throw IllegalStateException("Error enviando fragmento $chunkIndex (HTTP $code): $body")
            }
        } finally {
            conn.disconnect()
        }
    }

    fun completeTransfer(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        accessToken: String,
        transferId: String,
        byteCount: Long,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
    ) {
        val path = "/v1/transfers/$transferId/complete"
        val readTimeoutMs = ((byteCount / 2_500_000L + 90L) * 1000L).coerceIn(120_000L, 1_200_000L).toInt()
        val conn = openApiConnection(
            host = host,
            port = port,
            path = path,
            method = "POST",
            expectedFingerprintHex = expectedFingerprintHex,
            connectTimeoutMs = 30_000,
            readTimeoutMs = readTimeoutMs,
            relayBaseUrl = relayBaseUrl,
            pixelId = pixelId,
        )
        try {
            conn.setRequestProperty("Authorization", "Bearer $accessToken")
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.setFixedLengthStreamingMode(2)
            conn.outputStream.use { it.write("{}".toByteArray(Charsets.UTF_8)) }

            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) {
                throw IllegalStateException("Error finalizando transferencia (HTTP $code): $body")
            }
        } finally {
            conn.disconnect()
        }
    }

    fun getTransferStatus(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        accessToken: String,
        transferId: String,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
    ): TransferStatusResponse {
        val path = "/v1/transfers/$transferId"
        val conn = openApiConnection(
            host = host,
            port = port,
            path = path,
            method = "GET",
            expectedFingerprintHex = expectedFingerprintHex,
            connectTimeoutMs = 10_000,
            readTimeoutMs = 15_000,
            relayBaseUrl = relayBaseUrl,
            pixelId = pixelId,
        )
        try {
            conn.setRequestProperty("Authorization", "Bearer $accessToken")
            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) {
                throw IllegalStateException("HTTP $code: $body")
            }
            val j = JSONObject(body)
            return TransferStatusResponse(
                transferId = j.optString("transferId", transferId),
                state = j.optString("state", ""),
                sha256 = j.optString("sha256", "").ifBlank { null },
            )
        } finally {
            conn.disconnect()
        }
    }

    fun isTailscaleHost(host: String): Boolean {
        val parts = host.trim().split('.')
        if (parts.size != 4) return false
        val first = parts[0].toIntOrNull() ?: return false
        val second = parts[1].toIntOrNull() ?: return false
        return first == 100 && second in 64..127
    }

    private fun openApiConnection(
        host: String,
        port: Int,
        path: String,
        method: String,
        expectedFingerprintHex: String,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
    ): HttpURLConnection {
        if (!relayBaseUrl.isNullOrBlank() && !pixelId.isNullOrBlank()) {
            val base = relayBaseUrl.trim().trimEnd('/')
            val url = URL("$base/r/$pixelId$path")
            val conn = url.openConnection() as HttpURLConnection
            conn.requestMethod = method
            conn.connectTimeout = connectTimeoutMs
            conn.readTimeout = readTimeoutMs
            conn.useCaches = false
            return conn
        }
        return openConnection(host, port, path, method, expectedFingerprintHex, connectTimeoutMs, readTimeoutMs)
    }

    private fun openConnection(
        host: String,
        port: Int,
        path: String,
        method: String,
        expectedFingerprintHex: String,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
    ): HttpURLConnection {
        val normalizedExpected = expectedFingerprintHex.lowercase().replace(":", "")
        val pinnedTrust = arrayOf<TrustManager>(object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                val leaf = chain?.firstOrNull() ?: throw CertificateException("Missing certificate")
                val actual = sha256Hex(leaf.encoded)
                if (actual != normalizedExpected) {
                    throw CertificateException("TLS fingerprint mismatch: expected $normalizedExpected, got $actual")
                }
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        })
        val sslContext = SSLContext.getInstance("TLS").apply {
            init(null, pinnedTrust, SecureRandom())
        }
        return openPinnedConnection(host, port, path, method, sslContext, connectTimeoutMs, readTimeoutMs)
    }

    private fun openPinnedConnection(
        host: String,
        port: Int,
        path: String,
        method: String,
        sslContext: SSLContext,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
    ): HttpURLConnection {
        val url = URL("https", host, port, path)
        val localWifi = if (!isTailscaleHost(host)) preferredLocalWifiNetwork else null
        val conn = (runCatching { localWifi?.openConnection(url) as? HttpsURLConnection }.getOrNull()
            ?: (url.openConnection() as HttpsURLConnection))
        conn.sslSocketFactory = sslContext.socketFactory
        conn.hostnameVerifier = HostnameVerifier { _, _ -> true }
        conn.requestMethod = method
        conn.connectTimeout = connectTimeoutMs
        conn.readTimeout = readTimeoutMs
        conn.useCaches = false
        return conn
    }

    fun updateRetentionDays(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        accessToken: String,
        days: Int,
        relayBaseUrl: String? = null,
        pixelId: String? = null,
    ): Int {
        val conn = openApiConnection(
            host = host,
            port = port,
            path = "/v1/settings/retention",
            method = "POST",
            expectedFingerprintHex = expectedFingerprintHex,
            connectTimeoutMs = 10_000,
            readTimeoutMs = 12_000,
            relayBaseUrl = relayBaseUrl,
            pixelId = pixelId,
        )
        try {
            conn.setRequestProperty("Authorization", "Bearer $accessToken")
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            val req = JSONObject()
                .put("retentionDays", days.coerceIn(1, 90))
                .toString()
                .toByteArray(Charsets.UTF_8)
            conn.setFixedLengthStreamingMode(req.size)
            conn.outputStream.use { it.write(req) }

            val code = conn.responseCode
            val body = readResponseBody(conn)
            if (code !in 200..299) throw IllegalStateException("HTTP $code: $body")
            return JSONObject(body).optInt("retentionDays", days).coerceIn(1, 90)
        } finally {
            conn.disconnect()
        }
    }

    private fun parseHealth(j: JSONObject): HealthResponse {
        return HealthResponse(
            status = j.optString("status", ""),
            pixelId = j.optString("pixelId", ""),
            alias = j.optString("alias", "").ifBlank { null },
            freeBytes = j.optLong("freeBytes", 0L),
            port = j.optInt("port", 0).takeIf { it > 0 },
            lanIp = j.optString("lanIp", "").ifBlank { null },
            tailscaleIp = j.optString("tailscaleIp", "").ifBlank { null },
            monthlyUsedBytes = j.optLong("monthlyUsedBytes", 0L).coerceAtLeast(0L),
            monthlyLimitBytes = j.optLong("monthlyLimitBytes", com.pixelvault.MonthlyTransferQuota.MONTHLY_LIMIT_BYTES)
                .takeIf { it > 0L } ?: com.pixelvault.MonthlyTransferQuota.MONTHLY_LIMIT_BYTES,
            retentionDays = j.optInt("retentionDays", 2).coerceIn(1, 90),
        )
    }

    private fun readResponseBody(conn: HttpURLConnection): String {
        val stream: InputStream? = runCatching {
            if (conn.responseCode >= 400) conn.errorStream else conn.inputStream
        }.getOrNull() ?: conn.errorStream
        if (stream == null) return ""
        return stream.use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(4096)
            while (true) {
                val r = input.read(buf)
                if (r <= 0) break
                out.write(buf, 0, r)
            }
            out.toString(Charsets.UTF_8.name())
        }
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }
}
