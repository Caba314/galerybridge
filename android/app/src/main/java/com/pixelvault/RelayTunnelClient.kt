package com.pixelvault

import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.io.InputStream
import java.io.OutputStream
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Maintains a persistent outbound WebSocket tunnel from the Pixel Receiver to the PixelVault E2EE Relay.
 * Uses the exact 5-byte binary frame multiplexer implemented in relay-server/internal/relay/mux.go:
 *   [0]     frameType (1=OPEN, 2=DATA, 3=FIN, 4=RST)
 *   [1..4]  streamId  (uint32 big-endian)
 *   [5..]   payload   (raw HTTP/1.1 bytes)
 */
class RelayTunnelClient(
    private val relayBaseUrl: String,
    private val pixelId: String,
    private val relayToken: String,
    private val deviceId: String = "",
    private val onRelayedStream: (InputStream, OutputStream) -> Unit,
    private val onAuthorized: () -> Unit = {},
    private val onUnauthorized: () -> Unit = {},
) {
    companion object {
        private const val TAG = "PixelVaultRelay"
        private const val FRAME_OPEN: Byte = 1
        private const val FRAME_DATA: Byte = 2
        private const val FRAME_FIN: Byte = 3
        private const val FRAME_RST: Byte = 4
        private const val HEADER_SIZE = 5
        private const val MAX_WRITE_FRAME = 64 * 1024
    }

    private val client = OkHttpClient.Builder()
        .pingInterval(25, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .build()

    private val streamExecutor: ExecutorService = Executors.newCachedThreadPool()
    private val scheduler: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor()
    private val streams = ConcurrentHashMap<Int, PipedOutputStream>()
    private val stopped = AtomicBoolean(false)
    private val writeLock = Any()

    @Volatile
    private var activeWebSocket: WebSocket? = null

    @Volatile
    private var reconnectDelaySec = 2L

    fun start() {
        if (stopped.get()) return
        connect()
    }

    fun stop() {
        if (!stopped.compareAndSet(false, true)) return
        closeAllStreams()
        runCatching { activeWebSocket?.close(1000, "stopped") }
        activeWebSocket = null
        scheduler.shutdownNow()
        streamExecutor.shutdownNow()
        client.dispatcher.executorService.shutdown()
    }

    private fun buildWebSocketUrl(): String {
        val clean = relayBaseUrl.trim().trimEnd('/')
        val wsBase = when {
            clean.startsWith("https://", ignoreCase = true) -> "wss://" + clean.substring(8)
            clean.startsWith("http://", ignoreCase = true) -> "ws://" + clean.substring(7)
            clean.startsWith("wss://", ignoreCase = true) || clean.startsWith("ws://", ignoreCase = true) -> clean
            else -> "wss://$clean"
        }
        return "$wsBase/v1/tunnel/register?pixelId=$pixelId"
    }

    private fun connect() {
        if (stopped.get()) return
        val wsUrl = buildWebSocketUrl()
        val reqBuilder = Request.Builder().url(wsUrl)
        if (relayToken.isNotBlank()) {
            reqBuilder.header("X-Relay-Token", relayToken)
        }
        if (deviceId.isNotBlank()) {
            reqBuilder.header("X-Device-ID", deviceId)
        }
        Log.i(TAG, "Connecting relay tunnel to $wsUrl")
        activeWebSocket = client.newWebSocket(reqBuilder.build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                reconnectDelaySec = 2L
                Log.i(TAG, "Relay tunnel connected for pixelId=$pixelId")
                runCatching { onAuthorized() }
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                handleBinaryFrame(webSocket, bytes.toByteArray())
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                Log.w(TAG, "Relay tunnel closing code=$code reason=$reason")
                webSocket.close(1000, null)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (activeWebSocket === webSocket) activeWebSocket = null
                closeAllStreams()
                scheduleReconnect()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                Log.w(TAG, "Relay tunnel failed: ${t.message}")
                if (activeWebSocket === webSocket) activeWebSocket = null
                closeAllStreams()
                if (response?.code == 401 || response?.code == 403) {
                    Log.w(TAG, "Relay license rejected (${response.code}); halting reconnect loop")
                    stop()
                    runCatching { onUnauthorized() }
                    return
                }
                scheduleReconnect()
            }
        })
    }

    private fun scheduleReconnect() {
        if (stopped.get()) return
        val delay = reconnectDelaySec
        reconnectDelaySec = (reconnectDelaySec * 2).coerceAtMost(30L)
        runCatching {
            scheduler.schedule({ connect() }, delay, TimeUnit.SECONDS)
        }
    }

    private fun handleBinaryFrame(ws: WebSocket, data: ByteArray) {
        if (data.size < HEADER_SIZE) return
        val ftype = data[0]
        val streamId = ByteBuffer.wrap(data, 1, 4).int

        when (ftype) {
            FRAME_OPEN -> {
                if (stopped.get()) return
                val pipeIn = PipedInputStream(128 * 1024)
                val pipeOut = PipedOutputStream(pipeIn)
                streams[streamId] = pipeOut
                val streamOut = MuxOutputStream(ws, streamId)
                runCatching {
                    streamExecutor.execute {
                        try {
                            onRelayedStream(pipeIn, streamOut)
                        } catch (e: Exception) {
                            Log.w(TAG, "Relayed stream $streamId error: ${e.message}")
                        } finally {
                            runCatching { streamOut.close() }
                            runCatching { pipeIn.close() }
                            streams.remove(streamId)?.let { runCatching { it.close() } }
                        }
                    }
                }.onFailure {
                    streams.remove(streamId)
                    runCatching { pipeOut.close() }
                    runCatching { pipeIn.close() }
                }
            }
            FRAME_DATA -> {
                val out = streams[streamId] ?: return
                if (data.size > HEADER_SIZE) {
                    runCatching {
                        out.write(data, HEADER_SIZE, data.size - HEADER_SIZE)
                        out.flush()
                    }.onFailure {
                        streams.remove(streamId)?.let { s -> runCatching { s.close() } }
                    }
                }
            }
            FRAME_FIN, FRAME_RST -> {
                streams.remove(streamId)?.let { runCatching { it.close() } }
            }
        }
    }

    private fun sendFrame(ws: WebSocket, ftype: Byte, streamId: Int, buf: ByteArray?, off: Int, len: Int) {
        val frame = ByteArray(HEADER_SIZE + len)
        frame[0] = ftype
        frame[1] = ((streamId ushr 24) and 0xFF).toByte()
        frame[2] = ((streamId ushr 16) and 0xFF).toByte()
        frame[3] = ((streamId ushr 8) and 0xFF).toByte()
        frame[4] = (streamId and 0xFF).toByte()
        if (buf != null && len > 0) {
            System.arraycopy(buf, off, frame, HEADER_SIZE, len)
        }
        synchronized(writeLock) {
            ws.send(frame.toByteString(0, frame.size))
        }
    }

    private fun closeAllStreams() {
        val copy = streams.values.toList()
        streams.clear()
        copy.forEach { runCatching { it.close() } }
    }

    private inner class MuxOutputStream(
        private val ws: WebSocket,
        private val streamId: Int,
    ) : OutputStream() {
        private val closed = AtomicBoolean(false)

        override fun write(b: Int) {
            write(byteArrayOf(b.toByte()), 0, 1)
        }

        override fun write(b: ByteArray, off: Int, len: Int) {
            if (closed.get() || len <= 0) return
            var pos = off
            val end = off + len
            while (pos < end) {
                val chunk = minOf(MAX_WRITE_FRAME, end - pos)
                sendFrame(ws, FRAME_DATA, streamId, b, pos, chunk)
                pos += chunk
            }
        }

        override fun close() {
            if (closed.compareAndSet(false, true)) {
                runCatching { sendFrame(ws, FRAME_FIN, streamId, null, 0, 0) }
            }
        }
    }
}
