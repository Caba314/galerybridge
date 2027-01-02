package com.pixelvault

import android.content.Context
import android.os.Environment
import android.os.StatFs
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.BindException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.util.Locale
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Embedded HTTPS (TLS) server implementing PixelVault HTTP protocol v1.
 * Binary-safe HTTP/1.1 reader supporting Content-Length and chunked transfer encoding.
 */
class HttpProtocolServer(
    private val context: Context,
    private val store: PixelVaultStore,
    private val tlsMaterial: TlsCertificateManager.TlsMaterial,
    private val preferredPort: Int = 8443,
) {
    companion object {
        private const val TAG = "PixelVaultHttp"
        private const val MAX_HEADER_BYTES = 16 * 1024
        private const val MAX_JSON_BODY_BYTES = 64 * 1024L
        private const val SOCKET_TIMEOUT_MS = 30_000
        private const val IDLE_KEEPALIVE_TIMEOUT_MS = 8_000
        private val CHUNK_PATH_REGEX = Regex("^/v1/transfers/([A-Za-z0-9_-]+)/chunks/([0-9]+)$")
        private val COMPLETE_PATH_REGEX = Regex("^/v1/transfers/([A-Za-z0-9_-]+)/complete$")
        private val STATUS_PATH_REGEX = Regex("^/v1/transfers/([A-Za-z0-9_-]+)$")
    }

    // Up to 64 concurrent sockets with allowCoreThreadTimeOut(true) so idle keep-alive
    // connections from multiple senders/background sessions never starve new LAN requests,
    // while idle threads still expire cleanly after 15s.
    private val executor: ThreadPoolExecutor = ThreadPoolExecutor(
        64,
        64,
        15L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(),
    ).apply {
        allowCoreThreadTimeOut(true)
    }
    private val inFlightCompletions = ConcurrentHashMap<String, CompletableFuture<MediaVaultWriter.CommitResult>>()
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null

    @Volatile
    private var running = false

    val boundPort: Int
        get() = serverSocket?.localPort ?: -1

    @Synchronized
    fun start(): Int {
        if (running) return boundPort
        val socket = bindSslSocket()
        serverSocket = socket
        running = true

        acceptThread = Thread({
            while (running) {
                try {
                    val client = socket.accept()
                    executor.execute { handleConnection(client) }
                } catch (_: SocketException) {
                    if (!running) break
                } catch (e: IOException) {
                    if (running) {
                        Log.w(TAG, "Accept error: ${e.message}")
                    }
                }
            }
        }, "pixelvault-accept").apply { start() }

        return socket.localPort
    }

    @Synchronized
    fun stop() {
        running = false
        runCatching { serverSocket?.close() }
        serverSocket = null
        acceptThread?.interrupt()
        acceptThread = null
        executor.shutdownNow()
        runCatching { executor.awaitTermination(2, TimeUnit.SECONDS) }
    }

    private fun bindSslSocket(): SSLServerSocket {
        val factory = tlsMaterial.socketFactory
        val wildcard = InetAddress.getByName("0.0.0.0")
        val candidatePorts = (0..10)
            .map { preferredPort + it }
            .filter { it in 1024..65535 }

        for (port in candidatePorts) {
            var candidate: SSLServerSocket? = null
            try {
                candidate = (factory.createServerSocket() as SSLServerSocket).apply {
                    reuseAddress = true
                    needClientAuth = false
                    bind(InetSocketAddress(wildcard, port), 32)
                }
                return candidate
            } catch (_: BindException) {
                runCatching { candidate?.close() }
                // Try next sequential port when another PixelVault profile holds preferredPort.
            }
        }

        return (factory.createServerSocket() as SSLServerSocket).apply {
            reuseAddress = true
            needClientAuth = false
            bind(InetSocketAddress(wildcard, 0), 32)
        }
    }

    private fun handleConnection(socket: Socket) {
        var inRequest = false
        try {
            socket.soTimeout = SOCKET_TIMEOUT_MS
            socket.tcpNoDelay = true
            if (socket is SSLSocket) {
                socket.startHandshake()
            }
            val input = BufferedInputStream(socket.getInputStream(), 64 * 1024)
            val output = socket.getOutputStream()

            var isFirstRequest = true
            while (running && !socket.isClosed) {
                inRequest = false
                socket.soTimeout = if (isFirstRequest) SOCKET_TIMEOUT_MS else IDLE_KEEPALIVE_TIMEOUT_MS
                val headerBlock = readHeaderBlock(input) ?: break
                isFirstRequest = false
                socket.soTimeout = SOCKET_TIMEOUT_MS
                inRequest = true
                val parsed = parseHttpRequest(headerBlock)
                if (parsed == null) {
                    writeJson(output, 400, JSONObject().put("error", "Malformed HTTP request"))
                    break
                }

                if (parsed.headers["expect"].equals("100-continue", ignoreCase = true)) {
                    output.write("HTTP/1.1 100 Continue\r\n\r\n".toByteArray(Charsets.US_ASCII))
                    output.flush()
                }

                val isChunked = parsed.headers["transfer-encoding"]
                    ?.lowercase(Locale.US)
                    ?.contains("chunked") == true
                val contentLength = parsed.headers["content-length"]?.toLongOrNull()
                if (!isChunked && parsed.headers.containsKey("content-length") && (contentLength == null || contentLength < 0L)) {
                    writeJson(output, 400, JSONObject().put("error", "Invalid Content-Length"))
                    break
                }

                val maxBody = if (CHUNK_PATH_REGEX.matches(parsed.path)) {
                    PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L
                } else {
                    MAX_JSON_BODY_BYTES
                }

                val bodyStream: InputStream = when {
                    isChunked -> ChunkedInputStream(input, maxBody)
                    contentLength != null -> BoundedInputStream(input, contentLength)
                    else -> BoundedInputStream(input, 0L)
                }

                val keepAlive = dispatch(
                    req = parsed,
                    bodyStream = bodyStream,
                    contentLength = contentLength,
                    isChunked = isChunked,
                    output = output,
                    allowKeepAlive = parsed.wantsKeepAlive(),
                    isTailscale = MonthlyTransferQuota.isTailscaleAddress(socket.inetAddress),
                )
                if (!keepAlive) break
            }
        } catch (e: PayloadTooLargeException) {
            runCatching {
                writeJson(socket.getOutputStream(), 413, JSONObject().put("error", e.message ?: "Payload too large"))
            }
        } catch (e: IllegalArgumentException) {
            runCatching {
                writeJson(socket.getOutputStream(), 400, JSONObject().put("error", e.message ?: "Bad request"))
            }
        } catch (e: Exception) {
            val idleDisconnect = !inRequest && (
                e is java.net.SocketTimeoutException ||
                    e is EOFException ||
                    e is SocketException
                )
            if (!idleDisconnect) {
                Log.w(TAG, "Connection handling error: ${e.javaClass.simpleName}: ${e.message}")
                if (inRequest) {
                    runCatching {
                        writeJson(socket.getOutputStream(), 500, JSONObject().put("error", "Internal server error"))
                    }
                }
            }
        } finally {
            runCatching { socket.close() }
        }
    }

    /**
     * Handles a single HTTP/1.1 request arriving over the multiplexed WebSocket relay tunnel.
     */
    fun handleRelayedStream(rawInput: InputStream, output: OutputStream) {
        try {
            val input = BufferedInputStream(rawInput, 64 * 1024)
            val headerBlock = readHeaderBlock(input) ?: return
            val parsed = parseHttpRequest(headerBlock)
            if (parsed == null) {
                writeJson(output, 400, JSONObject().put("error", "Malformed HTTP request"))
                return
            }

            if (parsed.headers["expect"].equals("100-continue", ignoreCase = true)) {
                output.write("HTTP/1.1 100 Continue\r\n\r\n".toByteArray(Charsets.US_ASCII))
                output.flush()
            }

            val isChunked = parsed.headers["transfer-encoding"]
                ?.lowercase(Locale.US)
                ?.contains("chunked") == true
            val contentLength = parsed.headers["content-length"]?.toLongOrNull()
            if (!isChunked && parsed.headers.containsKey("content-length") && (contentLength == null || contentLength < 0L)) {
                writeJson(output, 400, JSONObject().put("error", "Invalid Content-Length"))
                return
            }

            val maxBody = if (CHUNK_PATH_REGEX.matches(parsed.path)) {
                PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L
            } else {
                MAX_JSON_BODY_BYTES
            }

            val bodyStream: InputStream = when {
                isChunked -> ChunkedInputStream(input, maxBody)
                contentLength != null -> BoundedInputStream(input, contentLength)
                else -> BoundedInputStream(input, 0L)
            }

            dispatch(
                req = parsed,
                bodyStream = bodyStream,
                contentLength = contentLength,
                isChunked = isChunked,
                output = output,
                allowKeepAlive = false,
                isTailscale = false,
                isRelayed = true,
            )
        } catch (e: PayloadTooLargeException) {
            runCatching {
                writeJson(output, 413, JSONObject().put("error", e.message ?: "Payload too large"))
            }
        } catch (e: IllegalArgumentException) {
            runCatching {
                writeJson(output, 400, JSONObject().put("error", e.message ?: "Bad request"))
            }
        } catch (e: Exception) {
            Log.w(TAG, "Relayed stream handling error: ${e.javaClass.simpleName}: ${e.message}")
            runCatching {
                writeJson(output, 500, JSONObject().put("error", "Internal server error"))
            }
        }
    }

    private fun dispatch(
        req: ParsedRequest,
        bodyStream: InputStream,
        contentLength: Long?,
        isChunked: Boolean,
        output: OutputStream,
        allowKeepAlive: Boolean,
        isTailscale: Boolean = false,
        isRelayed: Boolean = false,
    ): Boolean {
        if (req.method == "GET" && req.path == "/v1/health") {
            val drained = drainExact(bodyStream, MAX_JSON_BODY_BYTES)
            MediaVaultWriter.wakeGooglePhotosOnAppOpen(context)
            val routes = discoverLocalNetworkRoutes()
            val payload = JSONObject()
                .put("protocol", 1)
                .put("pixelId", store.pixelId)
                .put("alias", store.getInstanceAlias())
                .put("freeBytes", queryAvailableStorageBytes())
                .put("monthlyUsedBytes", MonthlyTransferQuota.usedBytes(context))
                .put("monthlyLimitBytes", MonthlyTransferQuota.MONTHLY_LIMIT_BYTES)
                .put("retentionDays", store.getRetentionDays())
                .put("port", boundPort)
            AdGateController.getProEmail(context).takeIf { it.isNotBlank() }?.let {
                payload.put("proEmail", it)
            }
            routes.lanIp?.let { payload.put("lanIp", it) }
            routes.tailscaleIp?.let { payload.put("tailscaleIp", it) }
            val keepAlive = allowKeepAlive && drained
            writeJson(output, 200, payload, keepAlive = keepAlive)
            return keepAlive
        }

        if (req.method == "POST" && req.path == "/v1/pair") {
            return handlePair(bodyStream, output, allowKeepAlive)
        }

        if (req.method == "POST" && req.path == "/v1/settings/retention") {
            val auth = store.authenticateDevice(req.headers["authorization"])
            if (auth == null) {
                drainQuietly(bodyStream, MAX_JSON_BODY_BYTES)
                writeJson(
                    output,
                    401,
                    JSONObject().put("error", "Unauthorized"),
                    extraHeaders = mapOf("WWW-Authenticate" to "Bearer"),
                )
                return false
            }
            val json = readJsonBody(bodyStream)
            val requestedDays = json?.optInt("retentionDays", -1) ?: -1
            if (requestedDays !in 1..90) {
                writeJson(output, 400, JSONObject().put("error", "retentionDays must be between 1 and 90"))
                return false
            }
            store.setRetentionDays(requestedDays)
            writeJson(
                output,
                200,
                JSONObject().put("retentionDays", store.getRetentionDays()),
                keepAlive = allowKeepAlive,
            )
            return allowKeepAlive
        }

        // All /v1/transfers endpoints require a valid Bearer token.
        if (req.path.startsWith("/v1/transfers")) {
            val auth = store.authenticateDevice(req.headers["authorization"])
            if (auth == null) {
                drainQuietly(bodyStream, MAX_JSON_BODY_BYTES)
                writeJson(
                    output,
                    401,
                    JSONObject().put("error", "Unauthorized"),
                    extraHeaders = mapOf("WWW-Authenticate" to "Bearer"),
                )
                return false
            }
            val deviceId = auth.deviceId

            if (req.method == "POST" || req.method == "PUT") {
                MediaVaultWriter.noteUploadActivity()
            }

            if (req.method == "POST" && req.path == "/v1/transfers") {
                val relayedRequest = isRelayed || req.headers["x-pixelvault-relayed"]?.trim() == "1"
                return handleBeginTransfer(deviceId, bodyStream, output, allowKeepAlive, isTailscale, relayedRequest)
            }

            CHUNK_PATH_REGEX.matchEntire(req.path)?.let { match ->
                if (req.method == "PUT") {
                    val transferId = match.groupValues[1]
                    val index = match.groupValues[2].toIntOrNull()
                    return if (index == null) {
                        drainQuietly(bodyStream, PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L)
                        writeJson(output, 400, JSONObject().put("error", "Invalid chunk index"))
                        false
                    } else {
                        val autoComplete = req.headers["x-pixelvault-complete"]?.trim() == "1"
                        val isEncrypted = req.headers["x-pixelvault-e2ee"]?.trim() == "1"
                        val relayedRequest = isRelayed || req.headers["x-pixelvault-relayed"]?.trim() == "1"
                        if (relayedRequest && !isEncrypted) {
                            drainQuietly(bodyStream, PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L)
                            writeJson(output, 400, JSONObject().put("error", "e2ee_required_for_relay"))
                            return false
                        }
                        handlePutChunk(
                            deviceId = deviceId,
                            e2eeKeyHex = auth.e2eeKeyHex,
                            isEncrypted = isEncrypted,
                            transferId = transferId,
                            index = index,
                            bodyStream = bodyStream,
                            declaredLength = if (isChunked) null else contentLength,
                            output = output,
                            allowKeepAlive = allowKeepAlive,
                            autoComplete = autoComplete,
                            isTailscale = isTailscale,
                            isRelayed = relayedRequest,
                        )
                    }
                }
            }

            COMPLETE_PATH_REGEX.matchEntire(req.path)?.let { match ->
                if (req.method == "POST") {
                    val drained = drainExact(bodyStream, MAX_JSON_BODY_BYTES)
                    return handleCompleteTransfer(
                        deviceId = deviceId,
                        transferId = match.groupValues[1],
                        output = output,
                        allowKeepAlive = allowKeepAlive && drained,
                    )
                }
            }

            STATUS_PATH_REGEX.matchEntire(req.path)?.let { match ->
                if (req.method == "GET") {
                    val drained = drainExact(bodyStream, MAX_JSON_BODY_BYTES)
                    return handleGetStatus(
                        deviceId = deviceId,
                        transferId = match.groupValues[1],
                        output = output,
                        allowKeepAlive = allowKeepAlive && drained,
                    )
                }
            }
        }

        drainQuietly(bodyStream, MAX_JSON_BODY_BYTES)
        writeJson(output, 404, JSONObject().put("error", "Not found"))
        return false
    }

    private fun handlePair(bodyStream: InputStream, output: OutputStream, allowKeepAlive: Boolean): Boolean {
        val json = readJsonBody(bodyStream)
        if (json == null) {
            writeJson(output, 400, JSONObject().put("error", "Invalid JSON body"))
            return false
        }
        val code = json.optString("pairingCode", "")
        val deviceName = json.optString("deviceName", "iPhone")
        val isPro = AdGateController.isProActive(context, store)
        if (!isPro && store.getSnapshot().pairedDevices.size >= 2) {
            writeJson(
                output,
                403,
                JSONObject()
                    .put("error", "free_sender_limit_reached")
                    .put(
                        "message",
                        L10n.t(
                            "El Plan Gratis permite máximo 2 emisores por receptor. Desvincula uno en el receptor o activa GaleryBridge Pro para vincular múltiples emisores.",
                            "The Free Plan allows up to 2 senders per receiver. Unlink one on the receiver or upgrade to GaleryBridge Pro to pair multiple senders.",
                        ),
                    ),
            )
            return false
        }
        val result = store.pairDevice(code, deviceName)
        if (result == null) {
            writeJson(output, 401, JSONObject().put("error", "Invalid or expired pairing code"))
            return false
        }
        MediaVaultWriter.ensureDeviceFolderSeedImageAsync(context, result.folderName)
        val routes = discoverLocalNetworkRoutes()
        val response = JSONObject()
            .put("deviceId", result.deviceId)
            .put("accessToken", result.accessToken)
            .put("pixelId", result.pixelId)
            .put("folderName", result.folderName)
            .put("e2eeKey", result.e2eeKeyHex)
            .put("port", boundPort)
        routes.lanIp?.let { response.put("lanIp", it) }
        routes.tailscaleIp?.let { response.put("tailscaleIp", it) }
        val relayUrl = store.getRelayUrl()
        val relayToken = store.getRelayToken()
        if (relayUrl.isNotBlank() && relayToken.isNotBlank()) {
            response.put("relayUrl", relayUrl)
        }
        writeJson(output, 200, response, keepAlive = allowKeepAlive)
        return allowKeepAlive
    }

    private data class DiscoveredRoutes(
        val lanIp: String?,
        val tailscaleIp: String?,
    )

    private fun discoverLocalNetworkRoutes(): DiscoveredRoutes {
        var bestLanIp: String? = null
        var bestLanScore = -1
        var tailscaleIp: String? = null
        runCatching {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            while (interfaces.hasMoreElements()) {
                val nif = interfaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                val ifName = nif.name.lowercase(Locale.US)
                val addrs = nif.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        if (isTailscaleAddress(ifName, ip)) {
                            if (tailscaleIp == null) tailscaleIp = ip
                        } else {
                            var score = 0
                            if (ifName.startsWith("wlan") || ifName.startsWith("eth")) score += 10
                            if (ifName.startsWith("rmnet") || ifName.startsWith("ccmni") || ifName.startsWith("clat")) score -= 10
                            if (addr.isSiteLocalAddress) score += 5
                            if (score > bestLanScore) {
                                bestLanScore = score
                                bestLanIp = ip
                            }
                        }
                    }
                }
            }
        }
        return DiscoveredRoutes(lanIp = bestLanIp, tailscaleIp = tailscaleIp)
    }

    private fun isTailscaleAddress(interfaceName: String, ip: String): Boolean {
        if (interfaceName.startsWith("tun", ignoreCase = true) ||
            interfaceName.contains("tailscale", ignoreCase = true)
        ) {
            return true
        }
        val parts = ip.split('.')
        if (parts.size != 4) return false
        val first = parts[0].toIntOrNull() ?: return false
        val second = parts[1].toIntOrNull() ?: return false
        return first == 100 && second in 64..127
    }

    private fun handleBeginTransfer(
        deviceId: String,
        bodyStream: InputStream,
        output: OutputStream,
        allowKeepAlive: Boolean,
        isTailscale: Boolean = false,
        isRelayed: Boolean = false,
    ): Boolean {
        val json = readJsonBody(bodyStream)
        if (json == null) {
            writeJson(output, 400, JSONObject().put("error", "Invalid JSON body"))
            return false
        }
        val assetId = json.optString("assetId", "")
        val filename = json.optString("filename", "")
        val mimeType = json.optString("mimeType", "")
        val byteCount = json.optLong("byteCount", -1L)
        val createdAt = json.optString("createdAt", "")
        val sha256 = json.optString("sha256", "")
        val preferredChunkBytes = if (json.has("preferredChunkBytes") && !json.isNull("preferredChunkBytes")) {
            json.optInt("preferredChunkBytes", PixelVaultStore.DEFAULT_CHUNK_BYTES)
        } else {
            null
        }

        if (assetId.isBlank() || filename.isBlank() || byteCount < 0L || sha256.isBlank()) {
            writeJson(output, 400, JSONObject().put("error", "Missing required transfer fields"))
            return false
        }

        val begin = try {
            store.beginTransfer(
                deviceIdRaw = deviceId,
                assetIdRaw = assetId,
                filenameRaw = filename,
                mimeTypeRaw = mimeType,
                byteCount = byteCount,
                createdAtRaw = createdAt,
                sha256Raw = sha256,
                preferredChunkBytes = preferredChunkBytes,
                availableStorageBytes = queryAvailableStorageBytes(),
            )
        } catch (e: PixelVaultStore.InsufficientStorageException) {
            writeJson(output, 507, JSONObject().put("error", e.message ?: "Insufficient storage on Pixel"))
            return false
        } catch (e: IllegalArgumentException) {
            writeJson(output, 400, JSONObject().put("error", e.message ?: "Invalid transfer metadata"))
            return false
        }

        if (!begin.alreadyReceived && isRelayed && !isTailscale) {
            val remainingBytes = store.computeRemainingBytes(begin)
            if (remainingBytes > 0L && MonthlyTransferQuota.wouldExceed(context, remainingBytes)) {
                writeJson(
                    output,
                    429,
                    JSONObject()
                        .put("error", "monthly_quota_exceeded")
                        .put("usedBytes", MonthlyTransferQuota.usedBytes(context))
                        .put("limitBytes", MonthlyTransferQuota.MONTHLY_LIMIT_BYTES)
                        .put(
                            "message",
                            L10n.t(
                                "Límite mensual de 45 GB alcanzado. Conecta por Tailscale para expandir el límite mensual.",
                                "Monthly 45 GB limit reached. Connect via Tailscale to expand your monthly limit.",
                            ),
                        ),
                )
                return false
            }
        }

        val receivedArray = JSONArray()
        begin.receivedChunks.forEach { receivedArray.put(it) }

        val response = JSONObject()
            .put("transferId", begin.record.transferId)
            .put("chunkBytes", begin.record.chunkBytes)
            .put("alreadyReceived", begin.alreadyReceived)
            .put("receivedChunks", receivedArray)
            .put("targetFolder", begin.record.targetFolder)
        writeJson(output, 200, response, keepAlive = allowKeepAlive)
        return allowKeepAlive
    }

    private fun handlePutChunk(
        deviceId: String,
        e2eeKeyHex: String?,
        isEncrypted: Boolean,
        transferId: String,
        index: Int,
        bodyStream: InputStream,
        declaredLength: Long?,
        output: OutputStream,
        allowKeepAlive: Boolean,
        autoComplete: Boolean = false,
        isTailscale: Boolean = false,
        isRelayed: Boolean = false,
    ): Boolean {
        if (isRelayed && !isTailscale && MonthlyTransferQuota.isExceeded(context)) {
            drainQuietly(bodyStream, PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L)
            writeJson(
                output,
                429,
                JSONObject()
                    .put("error", "monthly_quota_exceeded")
                    .put("usedBytes", MonthlyTransferQuota.usedBytes(context))
                    .put("limitBytes", MonthlyTransferQuota.MONTHLY_LIMIT_BYTES)
                    .put(
                        "message",
                        L10n.t(
                            "Límite mensual de 45 GB alcanzado. Conecta por Tailscale para expandir el límite mensual.",
                            "Monthly 45 GB limit reached. Connect via Tailscale to expand your monthly limit.",
                        ),
                    ),
            )
            return false
        }

        val existing = store.getTransfer(transferId)
        if (existing != null && existing.deviceId.isNotEmpty() && existing.deviceId != deviceId) {
            drainQuietly(bodyStream, PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L)
            writeJson(output, 403, JSONObject().put("error", "Forbidden for this device"))
            return false
        }

        val effectiveStream: InputStream
        val effectiveLength: Long?
        if (isEncrypted) {
            if (e2eeKeyHex.isNullOrBlank()) {
                drainQuietly(bodyStream, PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L)
                writeJson(output, 400, JSONObject().put("error", "Device missing E2EE key; re-pair required"))
                return false
            }
            val maxEnc = PixelVaultStore.MAX_CHUNK_BYTES.toLong() + 64L
            val encryptedBytes = readAllBounded(bodyStream, maxEnc)
            if (encryptedBytes == null) {
                writeJson(output, 413, JSONObject().put("error", "Encrypted chunk exceeds maximum size"))
                return false
            }
            val plaintext = try {
                E2eeCrypto.decryptChunk(e2eeKeyHex, transferId, index, encryptedBytes)
            } catch (e: Exception) {
                writeJson(output, 422, JSONObject().put("error", "E2EE decryption failed: ${e.message}"))
                return false
            }
            effectiveStream = ByteArrayInputStream(plaintext)
            effectiveLength = plaintext.size.toLong()
        } else {
            effectiveStream = bodyStream
            effectiveLength = declaredLength
        }

        return when (val result = store.saveChunk(transferId, index, effectiveStream, effectiveLength)) {
            is PixelVaultStore.ChunkSaveResult.Accepted -> {
                if (isRelayed && !isTailscale && result.newlyWritten && result.bytesWritten > 0L) {
                    MonthlyTransferQuota.addBytes(context, result.bytesWritten)
                }
                if (autoComplete) {
                    handleCompleteTransfer(
                        deviceId = deviceId,
                        transferId = transferId,
                        output = output,
                        allowKeepAlive = allowKeepAlive,
                    )
                } else {
                    writeJson(output, 200, JSONObject().put("accepted", true), keepAlive = allowKeepAlive)
                    allowKeepAlive
                }
            }
            is PixelVaultStore.ChunkSaveResult.Error -> {
                writeJson(output, result.httpCode, JSONObject().put("error", result.message))
                false
            }
        }
    }

    private fun readAllBounded(stream: InputStream, maxBytes: Long): ByteArray? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            val n = stream.read(buf)
            if (n == -1) break
            total += n
            if (total > maxBytes) return null
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    private fun handleCompleteTransfer(
        deviceId: String,
        transferId: String,
        output: OutputStream,
        allowKeepAlive: Boolean,
    ): Boolean {
        val record = store.getTransfer(transferId)
        if (record == null) {
            writeJson(output, 404, JSONObject().put("error", "Transfer not found"))
            return false
        }
        if (record.deviceId.isNotEmpty() && record.deviceId != deviceId) {
            writeJson(output, 403, JSONObject().put("error", "Forbidden for this device"))
            return false
        }

        if (record.state != PixelVaultStore.TransferState.RECEIVING) {
            val response = JSONObject()
                .put("state", PixelVaultStore.TransferState.HASH_VERIFIED.wireValue)
                .put("sha256", record.actualSha256 ?: record.expectedSha256)
                .put("mediaStoreUri", record.mediaStoreUri ?: "")
                .put("targetFolder", record.targetFolder)
            writeJson(output, 200, response, keepAlive = allowKeepAlive)
            return allowKeepAlive
        }

        val newFuture = CompletableFuture<MediaVaultWriter.CommitResult>()
        val existingFuture = inFlightCompletions.putIfAbsent(transferId, newFuture)
        val commit: MediaVaultWriter.CommitResult = if (existingFuture != null) {
            runCatching { existingFuture.get() }.getOrElse { err ->
                MediaVaultWriter.CommitResult.Error(500, "Failed awaiting in-flight completion: ${err.message}")
            }
        } else {
            try {
                // Re-read transfer after acquiring leader slot in case another request just finished.
                val latest = store.getTransfer(transferId)
                val result = if (latest != null && latest.state != PixelVaultStore.TransferState.RECEIVING) {
                    MediaVaultWriter.CommitResult.Success(
                        sha256 = latest.actualSha256 ?: latest.expectedSha256,
                        mediaStoreUri = latest.mediaStoreUri ?: "",
                        actualRelativePath = latest.targetFolder,
                    )
                } else {
                    val chunkFiles = store.collectOrderedChunksForCompletion(record)
                    if (chunkFiles == null) {
                        MediaVaultWriter.CommitResult.Error(400, "Missing or incomplete chunks")
                    } else {
                        when (val verified = MediaVaultWriter.verifyAndCommit(context, record, chunkFiles)) {
                            is MediaVaultWriter.CommitResult.Success -> {
                                store.updateTransferState(
                                    transferId = transferId,
                                    state = PixelVaultStore.TransferState.AWAITING_GOOGLE_PHOTOS,
                                    actualSha256 = verified.sha256,
                                    mediaStoreUri = verified.mediaStoreUri,
                                    actualTargetFolder = verified.actualRelativePath,
                                )
                                store.cleanupStaging(transferId)
                                verified
                            }
                            else -> verified
                        }
                    }
                }
                newFuture.complete(result)
                result
            } catch (t: Throwable) {
                val failure = MediaVaultWriter.CommitResult.Error(500, "Internal completion error: ${t.message}")
                newFuture.complete(failure)
                failure
            } finally {
                inFlightCompletions.remove(transferId, newFuture)
            }
        }

        return when (commit) {
            is MediaVaultWriter.CommitResult.Success -> {
                val response = JSONObject()
                    .put("state", PixelVaultStore.TransferState.HASH_VERIFIED.wireValue)
                    .put("sha256", commit.sha256)
                    .put("mediaStoreUri", commit.mediaStoreUri)
                    .put("targetFolder", commit.actualRelativePath)
                writeJson(output, 200, response, keepAlive = allowKeepAlive)
                allowKeepAlive
            }
            is MediaVaultWriter.CommitResult.HashMismatch -> {
                store.setLastError("SHA-256 mismatch en ${record.filename}")
                writeJson(
                    output,
                    422,
                    JSONObject()
                        .put("error", "SHA-256 mismatch")
                        .put("expected", commit.expected)
                        .put("actual", commit.actual),
                )
                false
            }
            is MediaVaultWriter.CommitResult.Error -> {
                store.setLastError(commit.message)
                writeJson(output, commit.httpCode, JSONObject().put("error", commit.message))
                false
            }
        }
    }

    private fun handleGetStatus(
        deviceId: String,
        transferId: String,
        output: OutputStream,
        allowKeepAlive: Boolean,
    ): Boolean {
        val record = store.getTransfer(transferId)
        if (record == null) {
            writeJson(output, 404, JSONObject().put("error", "Transfer not found"))
            return false
        }
        if (record.deviceId.isNotEmpty() && record.deviceId != deviceId) {
            writeJson(output, 403, JSONObject().put("error", "Forbidden for this device"))
            return false
        }
        val response = JSONObject()
            .put("transferId", record.transferId)
            .put("state", record.state.wireValue)
            .put("sha256", record.actualSha256 ?: record.expectedSha256)
            .put("targetFolder", record.targetFolder)
        if (record.mediaStoreUri != null) {
            response.put("mediaStoreUri", record.mediaStoreUri)
        }
        writeJson(output, 200, response, keepAlive = allowKeepAlive)
        return allowKeepAlive
    }

    private fun queryAvailableStorageBytes(): Long {
        return runCatching {
            val dir = Environment.getExternalStorageDirectory()
            StatFs(dir.absolutePath).availableBytes
        }.getOrElse {
            runCatching { context.filesDir.usableSpace }.getOrDefault(-1L)
        }
    }

    private fun readHeaderBlock(input: BufferedInputStream): String? {
        val buffer = ByteArrayOutputStream(1024)
        var prev3 = 0
        var prev2 = 0
        var prev1 = 0
        while (true) {
            val b = input.read()
            if (b == -1) {
                return if (buffer.size() == 0) null else buffer.toString(Charsets.ISO_8859_1.name())
            }
            buffer.write(b)
            if (buffer.size() > MAX_HEADER_BYTES) {
                throw PayloadTooLargeException("HTTP headers exceed maximum size")
            }
            if (prev3 == '\r'.code && prev2 == '\n'.code && prev1 == '\r'.code && b == '\n'.code) {
                break
            }
            if (prev1 == '\n'.code && b == '\n'.code) {
                break
            }
            prev3 = prev2
            prev2 = prev1
            prev1 = b
        }
        return buffer.toString(Charsets.ISO_8859_1.name())
    }

    private data class ParsedRequest(
        val method: String,
        val path: String,
        val httpVersion: String,
        val headers: Map<String, String>,
    ) {
        fun wantsKeepAlive(): Boolean {
            val conn = headers["connection"]?.lowercase(Locale.US) ?: ""
            val tokens = conn.split(',').map { it.trim() }
            return if (httpVersion == "HTTP/1.0") {
                tokens.contains("keep-alive")
            } else {
                !tokens.contains("close")
            }
        }
    }

    private fun parseHttpRequest(rawHeaders: String): ParsedRequest? {
        val lines = rawHeaders.split("\r\n", "\n").filter { it.isNotEmpty() }
        if (lines.isEmpty()) return null
        val requestParts = lines[0].trim().split(Regex("\\s+"))
        if (requestParts.size < 2) return null

        val method = requestParts[0].uppercase(Locale.US)
        val rawTarget = requestParts[1]
        val path = rawTarget.substringBefore('?')
        val httpVersion = if (requestParts.size >= 3) requestParts[2].uppercase(Locale.US) else "HTTP/1.1"

        val headers = LinkedHashMap<String, String>()
        for (i in 1 until lines.size) {
            val colon = lines[i].indexOf(':')
            if (colon > 0) {
                val key = lines[i].substring(0, colon).trim().lowercase(Locale.US)
                val value = lines[i].substring(colon + 1).trim()
                headers[key] = value
            }
        }
        return ParsedRequest(method = method, path = path, httpVersion = httpVersion, headers = headers)
    }

    private fun readJsonBody(bodyStream: InputStream): JSONObject? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8 * 1024)
        var total = 0L
        while (true) {
            val read = bodyStream.read(buf)
            if (read == -1) break
            total += read
            if (total > MAX_JSON_BODY_BYTES) {
                throw PayloadTooLargeException("JSON body exceeds maximum size")
            }
            out.write(buf, 0, read)
        }
        val text = out.toString(Charsets.UTF_8.name()).trim()
        if (text.isEmpty()) return null
        return runCatching { JSONObject(text) }.getOrNull()
    }

    private fun drainExact(bodyStream: InputStream, maxBytes: Long): Boolean {
        val buf = ByteArray(4096)
        var total = 0L
        return runCatching {
            while (total <= maxBytes) {
                val read = bodyStream.read(buf)
                if (read == -1) return@runCatching true
                total += read
            }
            false
        }.getOrDefault(false)
    }

    private fun drainQuietly(bodyStream: InputStream, maxBytes: Long) {
        drainExact(bodyStream, maxBytes)
    }

    private fun writeJson(
        output: OutputStream,
        statusCode: Int,
        body: JSONObject,
        extraHeaders: Map<String, String> = emptyMap(),
        keepAlive: Boolean = false,
    ) {
        val reason = when (statusCode) {
            200 -> "OK"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            403 -> "Forbidden"
            404 -> "Not Found"
            409 -> "Conflict"
            413 -> "Payload Too Large"
            422 -> "Unprocessable Entity"
            429 -> "Too Many Requests"
            507 -> "Insufficient Storage"
            else -> "Internal Server Error"
        }
        val jsonBytes = body.toString().toByteArray(Charsets.UTF_8)
        val sb = StringBuilder()
        sb.append("HTTP/1.1 ").append(statusCode).append(' ').append(reason).append("\r\n")
        sb.append("Content-Type: application/json; charset=utf-8\r\n")
        sb.append("Content-Length: ").append(jsonBytes.size).append("\r\n")
        if (keepAlive) {
            sb.append("Connection: keep-alive\r\n")
            sb.append("Keep-Alive: timeout=30, max=200\r\n")
        } else {
            sb.append("Connection: close\r\n")
        }
        for ((k, v) in extraHeaders) {
            sb.append(k).append(": ").append(v).append("\r\n")
        }
        sb.append("\r\n")

        val headerBytes = sb.toString().toByteArray(Charsets.US_ASCII)
        val responseBytes = ByteArray(headerBytes.size + jsonBytes.size)
        System.arraycopy(headerBytes, 0, responseBytes, 0, headerBytes.size)
        System.arraycopy(jsonBytes, 0, responseBytes, headerBytes.size, jsonBytes.size)
        output.write(responseBytes)
        output.flush()
    }

    private class PayloadTooLargeException(message: String) : IOException(message)

    private class BoundedInputStream(
        private val delegate: InputStream,
        private val limit: Long,
    ) : InputStream() {
        private var remaining = limit

        override fun read(): Int {
            if (remaining <= 0L) return -1
            val value = delegate.read()
            if (value != -1) remaining--
            return value
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (remaining <= 0L) return -1
            val toRead = minOf(len.toLong(), remaining).toInt()
            val read = delegate.read(b, off, toRead)
            if (read > 0) remaining -= read
            return read
        }
    }

    private class ChunkedInputStream(
        private val delegate: InputStream,
        private val maxTotalBytes: Long,
    ) : InputStream() {
        private var chunkRemaining = 0L
        private var eof = false
        private var totalRead = 0L

        override fun read(): Int {
            val single = ByteArray(1)
            val count = read(single, 0, 1)
            return if (count == -1) -1 else (single[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (eof) return -1
            if (chunkRemaining == 0L) {
                val sizeLine = readLineAscii() ?: throw EOFException("Unexpected EOF in chunked stream")
                val cleanHex = sizeLine.substringBefore(';').trim()
                val nextSize = cleanHex.toLongOrNull(16)
                    ?: throw IllegalArgumentException("Invalid chunk size: $cleanHex")
                if (nextSize < 0L) {
                    throw IllegalArgumentException("Negative chunk size: $cleanHex")
                }
                if (nextSize == 0L) {
                    // Consume trailing CRLF/trailers cleanly.
                    while (true) {
                        val trailer = readLineAscii() ?: break
                        if (trailer.isEmpty()) break
                    }
                    eof = true
                    return -1
                }
                chunkRemaining = nextSize
            }

            val toRead = minOf(len.toLong(), chunkRemaining).toInt()
            val read = delegate.read(b, off, toRead)
            if (read == -1) throw EOFException("Unexpected EOF inside chunk")
            totalRead += read
            if (totalRead > maxTotalBytes) {
                throw PayloadTooLargeException("Chunked payload exceeds maximum size")
            }
            chunkRemaining -= read
            if (chunkRemaining == 0L) {
                val c1 = delegate.read()
                val c2 = delegate.read()
                if (c1 != '\r'.code || c2 != '\n'.code) {
                    throw IOException("Missing CRLF after chunk payload")
                }
            }
            return read
        }

        private fun readLineAscii(): String? {
            val sb = StringBuilder()
            while (true) {
                val c = delegate.read()
                if (c == -1) return if (sb.isEmpty()) null else sb.toString()
                if (c == '\n'.code) break
                if (c != '\r'.code) sb.append(c.toChar())
                if (sb.length > 256) throw IOException("Chunk header line too long")
            }
            return sb.toString()
        }
    }
}
