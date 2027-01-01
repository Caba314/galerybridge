package com.pixelvault.sender

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.database.ContentObserver
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import com.pixelvault.AppRole
import com.pixelvault.DeviceRoleStore
import com.pixelvault.L10n
import com.pixelvault.MainActivity
import java.io.FileNotFoundException
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class SenderService : Service() {

    private lateinit var store: SenderStateStore
    private lateinit var nsdDiscovery: NsdPixelDiscovery
    private val mainHandler = Handler(Looper.getMainLooper())
    private val syncExecutor = Executors.newSingleThreadExecutor()
    private val isSyncRunning = AtomicBoolean(false)
    @Volatile
    private var isDestroyed = false
    private var mediaObserver: ContentObserver? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var wifiNetworkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile
    private var activeWifiNetwork: Network? = null
    @Volatile
    private var hadValidatedInternet: Boolean = true

    private val debouncedSyncRunnable = Runnable {
        if (!isDestroyed) {
            triggerSyncIfAllowed(force = false)
        }
    }

    private val watchdogRunnable = object : Runnable {
        override fun run() {
            if (isDestroyed) return
            triggerSyncIfAllowed(force = false)
            if (!isDestroyed) {
                mainHandler.postDelayed(this, WATCHDOG_INTERVAL_MS)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        isDestroyed = false
        store = SenderStateStore.getInstance(this)
        ensureNotificationChannel()
        val notif = buildNotification(L10n.t("Respaldo continuo listo", "Continuous backup ready"))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notif)
        }

        nsdDiscovery = NsdPixelDiscovery(this) { endpoints ->
            val creds = store.loadCredentials() ?: return@NsdPixelDiscovery
            val match = endpoints.firstOrNull { it.pixelId == creds.pixelId }
            if (match != null && (creds.lanHost != match.host || creds.lanPort != match.port)) {
                runCatching {
                    store.saveCredentials(
                        creds.copy(
                            lanHost = match.host,
                            lanPort = match.port,
                            pixelAlias = match.alias ?: creds.pixelAlias,
                        )
                    )
                }.onFailure { Log.w(TAG, "Failed to update LAN endpoint in encrypted store", it) }
            }
        }
        registerMediaObservers()
        registerNetworkCallback()
        mainHandler.postDelayed(watchdogRunnable, WATCHDOG_INTERVAL_MS)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (DeviceRoleStore.getRole(this) != AppRole.SENDER || intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        when (intent?.action) {
            ACTION_SYNC_NOW -> triggerSyncIfAllowed(force = true)
            else -> triggerSyncIfAllowed(force = false)
        }
        return START_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(TAG, "Foreground service timeout reached (startId=$startId, fgsType=$fgsType); stopping cleanly")
        isDestroyed = true
        mainHandler.removeCallbacksAndMessages(null)
        store.updateLiveStatus {
            it.copy(isSyncing = false, currentFile = null, statusText = L10n.t("Sincronización detenida", "Sync stopped"))
        }
        runCatching { GaleryBridgeWidgetProvider.refreshAll(this) }
        stopSelf(startId)
    }

    override fun onDestroy() {
        isDestroyed = true
        mediaObserver?.let { runCatching { contentResolver.unregisterContentObserver(it) } }
        mediaObserver = null
        networkCallback?.let { cb ->
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            runCatching { cm?.unregisterNetworkCallback(cb) }
        }
        wifiNetworkCallback?.let { cb ->
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            runCatching { cm?.unregisterNetworkCallback(cb) }
        }
        activeWifiNetwork = null
        PixelTlsClient.preferredLocalWifiNetwork = null
        networkCallback = null
        mainHandler.removeCallbacksAndMessages(null)
        runCatching { nsdDiscovery.stop() }
        store.updateLiveStatus {
            it.copy(isSyncing = false, currentFile = null, statusText = L10n.t("Sincronización detenida", "Sync stopped"))
        }
        runCatching { GaleryBridgeWidgetProvider.refreshAll(this) }
        syncExecutor.shutdownNow()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun registerMediaObservers() {
        val observer = object : ContentObserver(mainHandler) {
            override fun onChange(selfChange: Boolean, uri: Uri?) {
                if (isDestroyed) return
                mainHandler.removeCallbacks(debouncedSyncRunnable)
                mainHandler.postDelayed(debouncedSyncRunnable, 1500L)
            }
        }
        mediaObserver = observer
        contentResolver.registerContentObserver(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            true,
            observer,
        )
        contentResolver.registerContentObserver(
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            true,
            observer,
        )
    }

    private fun registerNetworkCallback() {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return

        // 1. Track local Wi-Fi even when the modem has NO WAN internet (NET_CAPABILITY_INTERNET removed)
        //    so LAN backups keep working offline and bind directly to the Wi-Fi interface.
        val wifiReq = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        val wifiCb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (isDestroyed) return
                activeWifiNetwork = network
                PixelTlsClient.preferredLocalWifiNetwork = network
                mainHandler.removeCallbacks(debouncedSyncRunnable)
                mainHandler.postDelayed(debouncedSyncRunnable, 1500L)
            }

            override fun onLost(network: Network) {
                if (activeWifiNetwork == network) {
                    activeWifiNetwork = null
                    PixelTlsClient.preferredLocalWifiNetwork = null
                    if (!isDestroyed && store.allowCellularSync) {
                        mainHandler.removeCallbacks(debouncedSyncRunnable)
                        mainHandler.postDelayed(debouncedSyncRunnable, 2500L)
                    }
                }
            }
        }
        wifiNetworkCallback = wifiCb
        runCatching { cm.registerNetworkCallback(wifiReq, wifiCb) }

        // 2. Track internet restoration (NET_CAPABILITY_VALIDATED false -> true) so remote/Relay
        //    backups automatically resume the moment modem internet comes back.
        val req = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (isDestroyed) return
                mainHandler.removeCallbacks(debouncedSyncRunnable)
                mainHandler.postDelayed(debouncedSyncRunnable, 2000L)
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                if (isDestroyed) return
                val validated = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                val wasValidated = hadValidatedInternet
                hadValidatedInternet = validated
                if (!wasValidated && validated) {
                    mainHandler.removeCallbacks(debouncedSyncRunnable)
                    mainHandler.postDelayed(debouncedSyncRunnable, 1500L)
                }
            }

            override fun onLost(network: Network) {
                hadValidatedInternet = false
            }
        }
        networkCallback = cb
        runCatching { cm.registerNetworkCallback(req, cb) }
    }

    private fun triggerSyncIfAllowed(force: Boolean) {
        if (isDestroyed || syncExecutor.isShutdown) return
        val creds = store.loadCredentials()
        if (creds == null) {
            updateNotification(L10n.t("Sin vincular a un dispositivo receptor", "Not paired with a receiver device"))
            store.updateLiveStatus {
                it.copy(
                    statusText = L10n.t(
                        "Pendiente de vincular con tu dispositivo receptor",
                        "Waiting to pair with your receiver device",
                    )
                )
            }
            return
        }
        if (!force && !store.autoSyncEnabled) {
            return
        }
        if (!store.allowCellularSync && !isOnUnmeteredLocalNetwork()) {
            store.updateLiveStatus {
                it.copy(
                    statusText = L10n.t(
                        "En espera de Wi-Fi (datos móviles desactivados)",
                        "Waiting for Wi-Fi (cellular data disabled)",
                    )
                )
            }
            updateNotification(L10n.t("En espera de Wi-Fi", "Waiting for Wi-Fi"))
            return
        }
        if (!hasMediaPermission()) {
            store.updateLiveStatus {
                it.copy(
                    statusText = L10n.t("Falta permiso de fotos y videos", "Photos & videos permission required"),
                    lastError = L10n.t("Otorga permiso de galería", "Grant gallery permission"),
                )
            }
            updateNotification(L10n.t("Falta permiso de fotos y videos", "Photos & videos permission required"))
            return
        }
        if (!isSyncRunning.compareAndSet(false, true)) {
            return
        }

        val submitted = runCatching {
            syncExecutor.execute {
                try {
                    if (!isDestroyed) {
                        runSyncCycle(creds, manualTrigger = force)
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "Uncaught error during sync cycle", e)
                    store.updateLiveStatus {
                        it.copy(
                            isSyncing = false,
                            currentFile = null,
                            lastError = e.message ?: L10n.t("Error de sincronización", "Sync error"),
                        )
                    }
                    updateNotification(L10n.t("Error de sincronización", "Sync error"))
                } finally {
                    isSyncRunning.set(false)
                }
            }
        }.isSuccess
        if (!submitted) {
            isSyncRunning.set(false)
        }
    }

    private fun isOnUnmeteredLocalNetwork(): Boolean {
        if (activeWifiNetwork != null) return true
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return true
        val active = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(active) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    private data class MediaCandidate(
        val assetKey: String,
        val assetId: String,
        val uri: Uri,
        val filename: String,
        val mimeType: String,
        val size: Long,
        val dateTakenMs: Long,
    )

    private enum class UploadOutcome {
        SUCCESS,
        ITEM_ERROR,
        NETWORK_ERROR,
        QUOTA_EXCEEDED,
    }

    private fun runSyncCycle(initialCreds: PairingCredentials, manualTrigger: Boolean) {
        var creds = initialCreds
        store.updateLiveStatus {
            it.copy(
                isSyncing = true,
                statusText = L10n.t("Buscando fotos y videos nuevos...", "Scanning for new photos and videos..."),
                lastError = null,
            )
        }
        runCatching { GaleryBridgeWidgetProvider.refreshAll(this) }

        try {
            val pending = queryPendingMedia()
            store.updateLiveStatus { it.copy(pendingCount = pending.size) }

            if (pending.isEmpty()) {
                store.updateLiveStatus {
                    it.copy(
                        isSyncing = false,
                        statusText = L10n.t("Todo respaldado en el receptor", "All backed up to receiver"),
                        currentFile = null,
                        pendingCount = 0,
                    )
                }
                updateNotification(
                    L10n.t(
                        "Todo respaldado (${store.completedCount()} archivos)",
                        "All backed up (${store.completedCount()} files)",
                    )
                )
                return
            }

            val endpoint = resolveHealthyEndpoint(creds)
            if (endpoint == null) {
                store.updateLiveStatus {
                    it.copy(
                        isSyncing = false,
                        statusText = L10n.t(
                            "${pending.size} pendientes (esperando Wi-Fi o red remota)",
                            "${pending.size} pending (waiting for Wi-Fi or remote network)",
                        ),
                        lastError = L10n.t(
                            "No se pudo conectar al receptor en LAN ni por red remota",
                            "Could not connect to receiver over LAN or remote network",
                        ),
                        currentFile = null,
                    )
                }
                updateNotification(
                    L10n.t(
                        "${pending.size} pendientes • Esperando conexión al receptor",
                        "${pending.size} pending • Waiting for receiver connection",
                    )
                )
                return
            }

            creds = store.loadCredentials() ?: creds
            store.updateLiveStatus {
                it.copy(
                    activeRoute = endpoint.routeLabel,
                    statusText = L10n.t("Enviando ${pending.size} archivos...", "Sending ${pending.size} files..."),
                )
            }

            val batchTotal = pending.size
            var completedInBatch = 0
            var remaining = pending.size
            var consecutiveFailures = 0
            var pausedForWifi = false
            var quotaExceeded = false
            val skippedInCycle = HashSet<String>()
            for (item in pending) {
                if (isDestroyed || Thread.currentThread().isInterrupted) break
                if (!store.autoSyncEnabled && !manualTrigger) break
                if (!store.allowCellularSync && !isOnUnmeteredLocalNetwork()) {
                    pausedForWifi = true
                    break
                }
                if (skippedInCycle.contains(item.assetKey)) continue

                store.updateLiveStatus {
                    it.copy(
                        currentFile = item.filename,
                        pendingCount = remaining,
                        statusText = L10n.t("Enviando ${item.filename}...", "Sending ${item.filename}..."),
                    )
                }
                updateLiveProgressNotification(
                    filename = item.filename,
                    completed = completedInBatch,
                    total = batchTotal,
                    routeLabel = endpoint.routeLabel,
                )

                when (uploadSingleMedia(creds, endpoint, item)) {
                    UploadOutcome.SUCCESS -> {
                        consecutiveFailures = 0
                        completedInBatch++
                        remaining--
                        store.updateLiveStatus { it.copy(pendingCount = remaining) }
                    }
                    UploadOutcome.ITEM_ERROR -> {
                        skippedInCycle.add(item.assetKey)
                        consecutiveFailures++
                        if (consecutiveFailures >= MAX_CONSECUTIVE_ITEM_FAILURES) {
                            break
                        }
                    }
                    UploadOutcome.NETWORK_ERROR -> {
                        break
                    }
                    UploadOutcome.QUOTA_EXCEEDED -> {
                        quotaExceeded = true
                        break
                    }
                }
            }

            if (isDestroyed) {
                store.updateLiveStatus {
                    it.copy(
                        isSyncing = false,
                        currentFile = null,
                        statusText = L10n.t("Sincronización detenida", "Sync stopped"),
                    )
                }
                return
            }
            val finalPending = queryPendingMedia().size
            if (quotaExceeded) {
                val quotaMsg = L10n.t(
                    "Límite mensual de 45 GB alcanzado. Conecta por Tailscale para expandir el límite.",
                    "Monthly 45 GB limit reached. Connect via Tailscale to expand your limit.",
                )
                store.updateLiveStatus {
                    it.copy(
                        isSyncing = false,
                        pendingCount = finalPending,
                        currentFile = null,
                        statusText = quotaMsg,
                        lastError = quotaMsg,
                    )
                }
                updateNotification(quotaMsg)
                return
            }
            if (pausedForWifi) {
                store.updateLiveStatus {
                    it.copy(
                        isSyncing = false,
                        pendingCount = finalPending,
                        currentFile = null,
                        statusText = L10n.t(
                            "En espera de Wi-Fi (datos móviles desactivados)",
                            "Waiting for Wi-Fi (cellular data disabled)",
                        ),
                    )
                }
                updateNotification(
                    L10n.t(
                        "En espera de Wi-Fi ($finalPending pendientes)",
                        "Waiting for Wi-Fi ($finalPending pending)",
                    )
                )
                return
            }
            store.updateLiveStatus {
                it.copy(
                    isSyncing = false,
                    pendingCount = finalPending,
                    currentFile = null,
                    statusText = if (finalPending == 0) {
                        L10n.t("Todo respaldado en el receptor", "All backed up to receiver")
                    } else {
                        L10n.t("$finalPending pendientes", "$finalPending pending")
                    },
                )
            }
            updateNotification(
                if (finalPending == 0) {
                    L10n.t(
                        "Todo respaldado (${store.completedCount()} archivos)",
                        "All backed up (${store.completedCount()} files)",
                    )
                } else {
                    L10n.t("$finalPending archivos pendientes", "$finalPending pending files")
                }
            )
        } finally {
            store.updateLiveStatus { it.copy(isSyncing = false, currentFile = null) }
            runCatching { GaleryBridgeWidgetProvider.refreshAll(this) }
        }
    }

    private data class ActiveEndpoint(
        val host: String,
        val port: Int,
        val routeLabel: String,
        val relayBaseUrl: String? = null,
    )

    private fun resolveHealthyEndpoint(creds: PairingCredentials): ActiveEndpoint? {
        val candidates = mutableListOf<ActiveEndpoint>()
        if (!creds.lanHost.isNullOrBlank()) {
            val lp = creds.lanPort ?: 8443
            candidates.add(ActiveEndpoint(creds.lanHost, lp, L10n.t("Wi-Fi Local", "Local Wi-Fi")))
        }
        if (creds.remoteHost.isNotBlank()) {
            val rp = creds.remotePort.takeIf { it > 0 } ?: 8443
            if (candidates.none { it.host == creds.remoteHost && it.port == rp }) {
                val label = if (PixelTlsClient.isTailscaleHost(creds.remoteHost)) "Tailscale" else L10n.t("Remoto", "Remote")
                candidates.add(ActiveEndpoint(creds.remoteHost, rp, label))
            }
        }
        if (!creds.relayBaseUrl.isNullOrBlank() && !creds.e2eeKeyHex.isNullOrBlank()) {
            candidates.add(
                ActiveEndpoint(
                    host = "",
                    port = 443,
                    routeLabel = "Relay E2EE",
                    relayBaseUrl = creds.relayBaseUrl,
                )
            )
        }

        probeHealthyCandidate(creds, candidates)?.let { return it }

        if (!isDestroyed && isOnUnmeteredLocalNetwork()) {
            val nsdCandidates = discoverMatchingNsdCandidates(creds.pixelId)
            if (nsdCandidates.isNotEmpty()) {
                probeHealthyCandidate(creds, nsdCandidates)?.let { return it }
            }
        }
        return null
    }

    private fun discoverMatchingNsdCandidates(pixelId: String): List<ActiveEndpoint> {
        runCatching { nsdDiscovery.start() }
        return try {
            val deadline = System.currentTimeMillis() + 2500L
            while (!isDestroyed && System.currentTimeMillis() < deadline) {
                val match = nsdDiscovery.currentEndpoints().firstOrNull { it.pixelId == pixelId }
                if (match != null) {
                    return listOf(ActiveEndpoint(match.host, match.port, L10n.t("Wi-Fi Local (NSD)", "Local Wi-Fi (NSD)")))
                }
                try {
                    Thread.sleep(250L)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
            }
            nsdDiscovery.currentEndpoints()
                .filter { it.pixelId == pixelId }
                .map { ActiveEndpoint(it.host, it.port, L10n.t("Wi-Fi Local (NSD)", "Local Wi-Fi (NSD)")) }
        } finally {
            runCatching { nsdDiscovery.stop() }
        }
    }

    private fun probeHealthyCandidate(
        creds: PairingCredentials,
        candidates: List<ActiveEndpoint>,
    ): ActiveEndpoint? {
        for (candidate in candidates) {
            val timeout = if (candidate.routeLabel.contains("Wi-Fi")) 3000 else 10000
            val health = runCatching {
                PixelTlsClient.getHealth(
                    host = candidate.host,
                    port = candidate.port,
                    expectedFingerprintHex = creds.tlsFingerprintHex,
                    timeoutMs = timeout,
                    relayBaseUrl = candidate.relayBaseUrl,
                    pixelId = creds.pixelId,
                )
            }.getOrNull() ?: continue

            if (health.pixelId != creds.pixelId) continue
            store.lastMonthlyUsedBytes = health.monthlyUsedBytes
            store.lastMonthlyLimitBytes = health.monthlyLimitBytes
            store.lastReceiverRetentionDays = health.retentionDays

            var updated = creds
            var changed = false
            if (!health.alias.isNullOrBlank() && health.alias != updated.pixelAlias) {
                updated = updated.copy(pixelAlias = health.alias)
                changed = true
            }
            if (!health.tailscaleIp.isNullOrBlank() && updated.remoteHost.isBlank()) {
                updated = updated.copy(
                    remoteHost = health.tailscaleIp,
                    remotePort = health.port ?: candidate.port,
                )
                changed = true
            }
            val resolvedPort = health.port ?: candidate.port
            if (!health.lanIp.isNullOrBlank() && (updated.lanHost != health.lanIp || updated.lanPort != resolvedPort)) {
                updated = updated.copy(
                    lanHost = health.lanIp,
                    lanPort = resolvedPort,
                )
                changed = true
            }
            if (changed) runCatching { store.saveCredentials(updated) }
            return candidate
        }
        return null
    }

    private fun uploadSingleMedia(
        creds: PairingCredentials,
        endpoint: ActiveEndpoint,
        item: MediaCandidate,
    ): UploadOutcome {
        return try {
            val sha256 = computeSha256(item.uri)
            val createdIso = formatIso8601(item.dateTakenMs)
            val begin = PixelTlsClient.beginTransfer(
                host = endpoint.host,
                port = endpoint.port,
                expectedFingerprintHex = creds.tlsFingerprintHex,
                accessToken = creds.accessToken,
                assetId = item.assetId,
                filename = item.filename,
                mimeType = item.mimeType,
                byteCount = item.size,
                createdAtIso = createdIso,
                sha256 = sha256,
                relayBaseUrl = endpoint.relayBaseUrl,
                pixelId = creds.pixelId,
            )

            if (begin.alreadyReceived) {
                store.markMediaCompleted(item.assetKey, sha256, item.filename, item.size)
                return UploadOutcome.SUCCESS
            }

            val chunkBytes = begin.chunkBytes
            val totalChunks = ((item.size + chunkBytes - 1) / chunkBytes).toInt().coerceAtLeast(1)
            val buffer = ByteArray(chunkBytes)

            contentResolver.openInputStream(item.uri)?.use { input ->
                for (chunkIndex in 0 until totalChunks) {
                    val readCount = readExactOrEof(input, buffer, chunkBytes)
                    if (readCount <= 0) break
                    if (begin.receivedChunks.contains(chunkIndex)) {
                        continue
                    }
                    PixelTlsClient.putChunk(
                        host = endpoint.host,
                        port = endpoint.port,
                        expectedFingerprintHex = creds.tlsFingerprintHex,
                        accessToken = creds.accessToken,
                        transferId = begin.transferId,
                        chunkIndex = chunkIndex,
                        bytes = buffer,
                        length = readCount,
                        relayBaseUrl = endpoint.relayBaseUrl,
                        pixelId = creds.pixelId,
                        e2eeKeyHex = if (endpoint.relayBaseUrl != null) creds.e2eeKeyHex else null,
                    )
                }
            } ?: throw IllegalStateException(L10n.t("No se pudo abrir ${item.filename}", "Could not open ${item.filename}"))

            try {
                PixelTlsClient.completeTransfer(
                    host = endpoint.host,
                    port = endpoint.port,
                    expectedFingerprintHex = creds.tlsFingerprintHex,
                    accessToken = creds.accessToken,
                    transferId = begin.transferId,
                    byteCount = item.size,
                    relayBaseUrl = endpoint.relayBaseUrl,
                    pixelId = creds.pixelId,
                )
            } catch (completeErr: Exception) {
                val recovered = runCatching {
                    val st = PixelTlsClient.getTransferStatus(
                        host = endpoint.host,
                        port = endpoint.port,
                        expectedFingerprintHex = creds.tlsFingerprintHex,
                        accessToken = creds.accessToken,
                        transferId = begin.transferId,
                        relayBaseUrl = endpoint.relayBaseUrl,
                        pixelId = creds.pixelId,
                    )
                    st.state != "receiving" && st.sha256.equals(sha256, ignoreCase = true)
                }.getOrDefault(false)
                if (!recovered) throw completeErr
            }

            store.markMediaCompleted(item.assetKey, sha256, item.filename, item.size)
            UploadOutcome.SUCCESS
        } catch (e: Exception) {
            val rawMsg = e.message.orEmpty()
            if (rawMsg.contains("monthly_quota_exceeded", ignoreCase = true)) {
                val quotaMsg = L10n.t(
                    "Límite mensual de 45 GB alcanzado. Conecta por Tailscale para expandir el límite.",
                    "Monthly 45 GB limit reached. Connect via Tailscale to expand your limit.",
                )
                store.updateLiveStatus {
                    it.copy(
                        lastError = quotaMsg,
                        statusText = quotaMsg,
                    )
                }
                return UploadOutcome.QUOTA_EXCEEDED
            }
            store.updateLiveStatus {
                it.copy(
                    lastError = "${item.filename}: ${e.message ?: L10n.t("Error de red", "Network error")}",
                    statusText = L10n.t("Error enviando ${item.filename}", "Error sending ${item.filename}"),
                )
            }
            classifyUploadError(e)
        }
    }

    private fun classifyUploadError(e: Exception): UploadOutcome {
        if (e is FileNotFoundException || e is SecurityException || e is IllegalArgumentException) {
            return UploadOutcome.ITEM_ERROR
        }
        if (e is IllegalStateException) {
            val msg = e.message.orEmpty()
            val isServerOrAuthFailure = msg.contains("HTTP 401") ||
                msg.contains("HTTP 403") ||
                msg.contains("HTTP 429") ||
                msg.contains("HTTP 507") ||
                msg.contains("HTTP 500") ||
                msg.contains("HTTP 502") ||
                msg.contains("HTTP 503") ||
                msg.contains("HTTP 504")
            return if (isServerOrAuthFailure) UploadOutcome.NETWORK_ERROR else UploadOutcome.ITEM_ERROR
        }
        return UploadOutcome.NETWORK_ERROR
    }

    private fun queryPendingMedia(): List<MediaCandidate> {
        val result = mutableListOf<MediaCandidate>()
        queryMediaCollection(
            collectionUri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            defaultMime = "image/jpeg",
            out = result,
        )
        if (store.includeVideos) {
            queryMediaCollection(
                collectionUri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                defaultMime = "video/mp4",
                out = result,
            )
        }
        val largeThreshold = 32L * 1024L * 1024L
        return result.sortedWith(
            compareBy<MediaCandidate> { it.size >= largeThreshold }
                .thenBy { it.dateTakenMs }
        )
    }

    private fun queryMediaCollection(
        collectionUri: Uri,
        defaultMime: String,
        out: MutableList<MediaCandidate>,
    ) {
        val dateTakenCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.MediaColumns.DATE_TAKEN
        } else {
            @Suppress("DEPRECATION")
            MediaStore.Images.Media.DATE_TAKEN
        }
        val cols = mutableListOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.MIME_TYPE,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_ADDED,
            dateTakenCol,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            cols.add(MediaStore.MediaColumns.RELATIVE_PATH)
            cols.add(MediaStore.MediaColumns.IS_PENDING)
        } else {
            @Suppress("DEPRECATION")
            cols.add(MediaStore.MediaColumns.DATA)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            cols.add(MediaStore.MediaColumns.IS_TRASHED)
        }

        contentResolver.query(
            collectionUri,
            cols.toTypedArray(),
            null,
            null,
            "${MediaStore.MediaColumns.DATE_ADDED} ASC",
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
            val nameIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
            val mimeIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
            val sizeIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
            val dateIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_ADDED)
            val dateTakenIdx = cursor.getColumnIndex(dateTakenCol)
            val relIdx = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                cursor.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
            } else -1
            val dataIdx = if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                @Suppress("DEPRECATION")
                cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
            } else -1
            val pendIdx = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                cursor.getColumnIndex(MediaStore.MediaColumns.IS_PENDING)
            } else -1
            val trashIdx = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                cursor.getColumnIndex(MediaStore.MediaColumns.IS_TRASHED)
            } else -1

            while (cursor.moveToNext()) {
                if (pendIdx >= 0 && cursor.getInt(pendIdx) != 0) continue
                if (trashIdx >= 0 && cursor.getInt(trashIdx) != 0) continue
                val relPath = when {
                    relIdx >= 0 -> cursor.getString(relIdx).orEmpty()
                    dataIdx >= 0 -> cursor.getString(dataIdx).orEmpty()
                    else -> ""
                }
                if (relPath.contains("GaleryBridge", ignoreCase = true)) continue

                val id = cursor.getLong(idIdx)
                val size = cursor.getLong(sizeIdx)
                if (size <= 0L) continue

                val filename = cursor.getString(nameIdx)?.takeIf { it.isNotBlank() } ?: "media_$id"
                if (filename.startsWith("._") || filename.startsWith(".pending")) continue
                if (store.skipScreenshots && (
                        relPath.contains("screenshot", ignoreCase = true) ||
                            relPath.contains("captura", ignoreCase = true) ||
                            filename.contains("screenshot", ignoreCase = true) ||
                            filename.startsWith("captura", ignoreCase = true)
                        )
                ) {
                    continue
                }
                val mime = cursor.getString(mimeIdx)?.takeIf { it.isNotBlank() } ?: defaultMime
                val dateSec = cursor.getLong(dateIdx)
                val rawDateTaken = if (dateTakenIdx >= 0) cursor.getLong(dateTakenIdx) else 0L
                val dateTakenMs = when {
                    rawDateTaken > 0L -> rawDateTaken
                    dateSec > 0L -> dateSec * 1000L
                    else -> System.currentTimeMillis()
                }
                val assetKey = "${collectionUri.lastPathSegment}_$id:$size"
                if (store.isMediaCompleted(assetKey)) continue

                out.add(
                    MediaCandidate(
                        assetKey = assetKey,
                        assetId = "android-$id-$size",
                        uri = ContentUris.withAppendedId(collectionUri, id),
                        filename = filename,
                        mimeType = mime,
                        size = size,
                        dateTakenMs = dateTakenMs,
                    )
                )
            }
        }
    }

    private fun computeSha256(uri: Uri): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(256 * 1024)
        contentResolver.openInputStream(uri)?.use { input ->
            while (true) {
                val r = input.read(buf)
                if (r <= 0) break
                md.update(buf, 0, r)
            }
        } ?: throw IllegalStateException(L10n.t("No se pudo leer archivo para SHA-256", "Could not read file for SHA-256"))
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun readExactOrEof(input: java.io.InputStream, buf: ByteArray, target: Int): Int {
        var total = 0
        while (total < target) {
            val r = input.read(buf, total, target - total)
            if (r <= 0) break
            total += r
        }
        return total
    }

    private fun formatIso8601(ms: Long): String {
        val sdf = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        sdf.timeZone = TimeZone.getTimeZone("UTC")
        return sdf.format(Date(ms))
    }

    private fun hasMediaPermission(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED ||
                checkSelfPermission(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
        } else {
            checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            val ch = NotificationChannel(
                CHANNEL_ID,
                L10n.t("GaleryBridge Emisor", "GaleryBridge Sender"),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                setSound(null, null)
                enableVibration(false)
                setShowBadge(false)
            }
            nm.createNotificationChannel(ch)
        }
    }

    private fun buildNotification(text: String): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return com.pixelvault.LiveStatusNotificationHelper.buildLiveNotification(
            context = this,
            channelId = CHANNEL_ID,
            smallIconRes = android.R.drawable.ic_menu_upload,
            title = L10n.t("GaleryBridge (Emisor)", "GaleryBridge (Sender)"),
            contentText = text,
            contentIntent = openIntent,
            isActiveTransfer = false,
        )
    }

    private fun updateLiveProgressNotification(
        filename: String,
        completed: Int,
        total: Int,
        routeLabel: String,
    ) {
        if (isDestroyed) return
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val safeTotal = total.coerceAtLeast(1)
        val safeCompleted = completed.coerceIn(0, safeTotal)
        val pct = ((safeCompleted * 100) / safeTotal).coerceIn(0, 100)
        val rawChip = "$safeCompleted/$safeTotal"
        val chip = if (rawChip.length > 7) "$pct%" else rawChip
        val notification = com.pixelvault.LiveStatusNotificationHelper.buildLiveNotification(
            context = this,
            channelId = CHANNEL_ID,
            smallIconRes = android.R.drawable.ic_menu_upload,
            title = L10n.t("GaleryBridge · Respaldando", "GaleryBridge · Backing up"),
            contentText = "$filename · $routeLabel",
            contentIntent = openIntent,
            isActiveTransfer = true,
            progressCurrent = safeCompleted,
            progressMax = safeTotal,
            indeterminate = false,
            shortChipText = chip,
            subText = "$rawChip · $pct%",
        )
        val nm = getSystemService(NotificationManager::class.java)
        nm.notify(NOTIFICATION_ID, notification)
    }

    private fun updateNotification(text: String) {
        if (isDestroyed) return
        val nm = getSystemService(NotificationManager::class.java)
        nm.notify(NOTIFICATION_ID, buildNotification(text))
    }

    companion object {
        private const val TAG = "PixelVaultSender"
        private const val MAX_CONSECUTIVE_ITEM_FAILURES = 3
        const val ACTION_SYNC_NOW = "com.pixelvault.sender.SYNC_NOW"
        const val ACTION_STOP = "com.pixelvault.sender.STOP"
        private const val CHANNEL_ID = "pixelvault_sender_live"
        private const val NOTIFICATION_ID = 2001
        private const val WATCHDOG_INTERVAL_MS = 15 * 60 * 1000L

        fun start(context: Context, action: String? = null): Boolean {
            val intent = Intent(context, SenderService::class.java).apply {
                if (action != null) this.action = action
            }
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (e: Exception) {
                Log.w(TAG, "Unable to start SenderService (${e.javaClass.simpleName}): ${e.message}")
                false
            }
        }

        fun syncNow(context: Context): Boolean {
            return start(context, ACTION_SYNC_NOW)
        }

        fun stop(context: Context) {
            runCatching { context.stopService(Intent(context, SenderService::class.java)) }
        }
    }
}
