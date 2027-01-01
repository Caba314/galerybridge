package com.pixelvault

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

/**
 * Foreground service hosting the authenticated HTTPS receiver, NSD/mDNS advertisement,
 * automatic network/lock self-healing, and 15-day internal storage cleanup for Pictures/GaleryBridge.
 */
class ReceiverService : Service() {

    companion object {
        private const val TAG = "PixelVaultService"
        private const val CHANNEL_ID = "pixelvault_receiver_live"
        private const val NOTIFICATION_ID = 1001
        private const val NOTIFICATION_THROTTLE_MS = 400L
        private const val SERVICE_TYPE = "_galerybridge._tcp."
        private const val CLEANUP_INTERVAL_HOURS = 6L
        private const val WATCHDOG_INTERVAL_MINUTES = 15L
        const val ACTION_START = "com.pixelvault.action.START"
        const val ACTION_STOP = "com.pixelvault.action.STOP"
        const val ACTION_RESTART = "com.pixelvault.action.RESTART"
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val notifLock = Any()
    private var lastNotifAtMs: Long = 0L
    private var lastNotifReceiving: Boolean = false
    private var pendingNotifText: String? = null
    private var pendingNotifSnap: PixelVaultStore.Snapshot? = null
    private var pendingNotifScheduled: Boolean = false
    private val flushNotifRunnable = Runnable {
        val text: String?
        val snap: PixelVaultStore.Snapshot?
        synchronized(notifLock) {
            pendingNotifScheduled = false
            text = pendingNotifText
            snap = pendingNotifSnap
            pendingNotifText = null
            pendingNotifSnap = null
            if (text != null) {
                lastNotifAtMs = SystemClock.elapsedRealtime()
                lastNotifReceiving = (snap?.receivingCount ?: 0) > 0
            }
        }
        if (!isDestroyed && text != null) {
            postNotificationNow(text, snap)
        }
    }
    private var cleanupScheduler: ScheduledExecutorService? = null
    private lateinit var store: PixelVaultStore
    private var httpServer: HttpProtocolServer? = null
    @Volatile
    private var relayClient: RelayTunnelClient? = null
    private var nsdManager: NsdManager? = null
    @Volatile
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var lastTlsFingerprintHex: String? = null

    @Volatile
    private var started = false

    @Volatile
    private var explicitStopRequested = false

    @Volatile
    private var isDestroyed = false

    private val snapshotListener: (PixelVaultStore.Snapshot) -> Unit = { snap ->
        if (!isDestroyed && snap.serverRunning && snap.port != null) {
            val summary = L10n.t(
                "${snap.instanceAlias} · Puerto ${snap.port} · ${snap.storedOnPixelCount} en receptor · ${snap.purgedCount} liberados",
                "${snap.instanceAlias} · Port ${snap.port} · ${snap.storedOnPixelCount} on receiver · ${snap.purgedCount} freed",
            )
            updateNotification(summary, snap)
        }
    }

    override fun onCreate() {
        super.onCreate()
        isDestroyed = false
        store = PixelVaultStore.getInstance(this)
        ensureNotificationChannel()
        val notif = buildNotification(L10n.t("Iniciando receptor HTTPS...", "Starting HTTPS receiver..."), null)
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notif, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notif)
        }
        store.addListener(snapshotListener)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP || DeviceRoleStore.getRole(this) != AppRole.RECEIVER) {
            if (intent?.action == ACTION_STOP) {
                DeviceRoleStore.setReceiverManuallyStopped(this, true)
            }
            explicitStopRequested = true
            stopSelf()
            return START_NOT_STICKY
        }
        explicitStopRequested = false

        if (intent?.action == ACTION_RESTART && started) {
            runOnWorker {
                if (isDestroyed) return@runOnWorker
                stopRelayTunnel()
                unregisterNsd()
                runCatching { httpServer?.stop() }
                httpServer = null
                startReceiverPipeline()
            }
            return START_STICKY
        }

        if (!started) {
            started = true
            if (AdGateController.isProActive(this, store)) {
                acquireConnectivityLocks()
            }
            registerNetworkCallback()
            runOnWorker { startReceiverPipeline() }
            startRetentionScheduler()
        } else {
            runOnWorker { ensureReceiverHealthy() }
        }
        return if (AdGateController.isProActive(this, store)) START_STICKY else START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(TAG, "Foreground service timeout reached (startId=$startId, fgsType=$fgsType); stopping cleanly")
        // On Android 15+, immediate FGS restart after dataSync timeout is forbidden until quota resets.
        explicitStopRequested = true
        started = false
        stopSelf(startId)
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        if (!explicitStopRequested &&
            android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.S &&
            DeviceRoleStore.getRole(this) == AppRole.RECEIVER &&
            AdGateController.isProActive(this, store)
        ) {
            scheduleSelfRestart()
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        isDestroyed = true
        started = false
        mainHandler.removeCallbacks(flushNotifRunnable)
        store.removeListener(snapshotListener)
        cleanupScheduler?.shutdownNow()
        cleanupScheduler = null
        unregisterNetworkCallback()
        stopRelayTunnel()
        unregisterNsd()
        runCatching { httpServer?.stop() }
        httpServer = null
        releaseConnectivityLocks()
        store.updateServerState(
            running = false,
            port = null,
            fingerprintColon = null,
            preserveError = true,
        )
        worker.shutdownNow()
        if (!explicitStopRequested &&
            DeviceRoleStore.getRole(this) == AppRole.RECEIVER &&
            AdGateController.isProActive(this, store)
        ) {
            scheduleSelfRestart()
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun runOnWorker(block: () -> Unit) {
        if (isDestroyed || worker.isShutdown) return
        runCatching {
            worker.execute {
                if (isDestroyed) return@execute
                block()
            }
        }
    }

    private fun scheduleSelfRestart() {
        runCatching {
            val alarmManager = getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
            val restartIntent = Intent(applicationContext, ReceiverService::class.java).apply {
                action = ACTION_START
            }
            val pending = PendingIntent.getForegroundService(
                applicationContext,
                2001,
                restartIntent,
                PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_IMMUTABLE,
            )
            val triggerAt = SystemClock.elapsedRealtime() + 1_500L
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S &&
                !alarmManager.canScheduleExactAlarms()
            ) {
                alarmManager.setAndAllowWhileIdle(
                    AlarmManager.ELAPSED_REALTIME_WAKEUP,
                    triggerAt,
                    pending,
                )
            } else {
                alarmManager.setExactAndAllowWhileIdle(
                    AlarmManager.ELAPSED_REALTIME_WAKEUP,
                    triggerAt,
                    pending,
                )
            }
        }
    }

    private fun startReceiverPipeline() {
        if (isDestroyed) return
        var startedServer: HttpProtocolServer? = null
        try {
            val tlsMaterial = TlsCertificateManager.getOrCreateTlsMaterial()
            if (isDestroyed) return
            lastTlsFingerprintHex = tlsMaterial.sha256FingerprintHex
            val server = HttpProtocolServer(
                context = applicationContext,
                store = store,
                tlsMaterial = tlsMaterial,
                preferredPort = store.getPreferredPort(),
            )
            val port = server.start()
            startedServer = server
            if (isDestroyed) {
                runCatching { server.stop() }
                return
            }
            httpServer = server

            store.updateServerState(
                running = true,
                port = port,
                fingerprintColon = tlsMaterial.sha256FingerprintColon,
                error = null,
            )
            val alias = store.getInstanceAlias()
            if (!isDestroyed) {
                registerNsd(port, tlsMaterial.sha256FingerprintHex, alias)
                startRelayTunnelIfConfigured()
            }
        } catch (e: Exception) {
            runCatching { startedServer?.stop() }
            Log.e(TAG, "Failed to start receiver", e)
            // Prevent an infinite 1.5s AlarmManager restart loop when startup fails.
            explicitStopRequested = true
            store.updateServerState(
                running = false,
                port = null,
                fingerprintColon = null,
                error = L10n.t("Error al iniciar TLS/HTTPS: ${e.message}", "Failed to start TLS/HTTPS: ${e.message}"),
            )
            stopSelf()
        }
    }

    private fun startRelayTunnelIfConfigured() {
        stopRelayTunnel()
        val relayUrl = store.getRelayUrl().trim()
        val relayToken = store.getRelayToken().trim()
        if (relayUrl.isBlank() || relayToken.isBlank() || isDestroyed) return
        val isOfficialProRelay = relayUrl.trimEnd('/').equals(
            PixelVaultStore.DEFAULT_RELAY_URL.trimEnd('/'),
            ignoreCase = true,
        ) && relayToken.startsWith("GB-", ignoreCase = true)
        val client = RelayTunnelClient(
            relayBaseUrl = relayUrl,
            pixelId = store.pixelId,
            relayToken = relayToken,
            deviceId = AdGateController.persistentDeviceFingerprint(applicationContext, store.pixelId),
            onRelayedStream = { input, output ->
                httpServer?.handleRelayedStream(input, output)
            },
            onAuthorized = {
                if (isOfficialProRelay) {
                    AdGateController.setProVerified(applicationContext, relayToken, true)
                    acquireConnectivityLocks()
                }
            },
            onUnauthorized = {
                if (isOfficialProRelay) {
                    AdGateController.setProVerified(applicationContext, relayToken, false)
                    releaseConnectivityLocks()
                }
            },
        )
        relayClient = client
        client.start()
    }

    private fun stopRelayTunnel() {
        runCatching { relayClient?.stop() }
        relayClient = null
    }

    private fun ensureReceiverHealthy() {
        if (isDestroyed || !started || explicitStopRequested) return
        if (AdGateController.isProActive(this, store)) {
            ensureLocksHeld()
        }
        val srv = httpServer
        if (srv == null || srv.boundPort <= 0) {
            Log.w(TAG, "Watchdog detected stopped HTTP server; restarting pipeline")
            startReceiverPipeline()
            return
        }
        if (registrationListener == null) {
            val fp = lastTlsFingerprintHex
            if (fp != null) {
                registerNsd(srv.boundPort, fp, store.getInstanceAlias())
            }
        }
    }

    private fun startRetentionScheduler() {
        cleanupScheduler?.shutdownNow()
        val scheduler = Executors.newSingleThreadScheduledExecutor()
        cleanupScheduler = scheduler
        scheduler.scheduleWithFixedDelay(
            { runRetentionCleanupSafe() },
            5L,
            TimeUnit.HOURS.toSeconds(CLEANUP_INTERVAL_HOURS),
            TimeUnit.SECONDS,
        )
        scheduler.scheduleWithFixedDelay(
            { runOnWorker { ensureReceiverHealthy() } },
            WATCHDOG_INTERVAL_MINUTES,
            WATCHDOG_INTERVAL_MINUTES,
            TimeUnit.MINUTES,
        )
    }

    private fun runRetentionCleanupSafe() {
        runCatching {
            val result = store.runRetentionCleanup(applicationContext)
            Log.i(
                TAG,
                "15-day retention cleanup: checked=${result.checkedCount}, deleted=${result.deletedMediaCount}, " +
                    "clearedAbsent=${result.clearedAbsentCount}, stale=${result.staleIncompleteCount}, failed=${result.failedCount}",
            )
        }.onFailure { err ->
            Log.w(TAG, "Retention cleanup failed: ${err.message}")
        }
    }

    private fun registerNetworkCallback() {
        if (isDestroyed) return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        connectivityManager = cm
        val req = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .addTransportType(NetworkCapabilities.TRANSPORT_VPN)
            .build()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                runOnWorker {
                    if (isDestroyed || !started || explicitStopRequested) return@runOnWorker
                    ensureLocksHeld()
                    val srv = httpServer
                    val fp = lastTlsFingerprintHex
                    if (srv != null && srv.boundPort > 0 && fp != null) {
                        registerNsd(srv.boundPort, fp, store.getInstanceAlias())
                    }
                }
            }
        }
        networkCallback = callback
        runCatching { cm.registerNetworkCallback(req, callback) }
    }

    private fun unregisterNetworkCallback() {
        val cm = connectivityManager ?: return
        val cb = networkCallback ?: return
        networkCallback = null
        runCatching { cm.unregisterNetworkCallback(cb) }
    }

    private fun registerNsd(port: Int, fingerprintHex: String, alias: String) {
        if (isDestroyed) return
        unregisterNsd()
        val manager = getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsdManager = manager

        val safeAlias = alias
            .replace(Regex("[^A-Za-z0-9_-]+"), "-")
            .trim('-')
            .take(24)
            .ifEmpty { "Pixel" }
        val serviceLabel = "GaleryBridge-$safeAlias-${store.pixelId.takeLast(4)}".take(60)

        val info = NsdServiceInfo().apply {
            serviceName = serviceLabel
            serviceType = SERVICE_TYPE
            setPort(port)
            setAttribute("protocol", "1")
            setAttribute("pixelId", store.pixelId)
            setAttribute("fp", fingerprintHex.take(16))
            setAttribute("alias", alias)
        }

        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                Log.i(TAG, "NSD registered: ${serviceInfo.serviceName} on port $port")
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "NSD registration failed: code=$errorCode")
                if (registrationListener === this) {
                    registrationListener = null
                }
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {
                Log.i(TAG, "NSD unregistered")
            }

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "NSD unregistration failed: code=$errorCode")
            }
        }

        registrationListener = listener
        runCatching {
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        }.onFailure { err ->
            Log.w(TAG, "Unable to register NSD service: ${err.message}")
            if (registrationListener === listener) {
                registrationListener = null
            }
        }
    }

    private fun unregisterNsd() {
        val manager = nsdManager ?: return
        val listener = registrationListener ?: return
        registrationListener = null
        runCatching { manager.unregisterService(listener) }
    }

    private val connectivityLock = Any()

    @Suppress("DEPRECATION")
    private fun acquireConnectivityLocks() {
        synchronized(connectivityLock) {
            if (isDestroyed) return
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm != null) {
                if (wakeLock == null) {
                    wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PixelVault::ReceiverWakeLock").apply {
                        setReferenceCounted(false)
                    }
                }
                if (wakeLock?.isHeld != true) {
                    runCatching { wakeLock?.acquire() }
                }
            }

            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            if (wm != null) {
                if (wifiLock == null) {
                    wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "PixelVault::WifiLock").apply {
                        setReferenceCounted(false)
                    }
                }
                if (wifiLock?.isHeld != true) {
                    runCatching { wifiLock?.acquire() }
                }

                if (multicastLock == null) {
                    multicastLock = wm.createMulticastLock("PixelVault::MulticastLock").apply {
                        setReferenceCounted(false)
                    }
                }
                if (multicastLock?.isHeld != true) {
                    runCatching { multicastLock?.acquire() }
                }
            }
        }
    }

    private fun ensureLocksHeld() {
        synchronized(connectivityLock) {
            if (isDestroyed) return
            wakeLock?.let { lock ->
                if (!lock.isHeld) runCatching { lock.acquire() }
            }
            wifiLock?.let { lock ->
                if (!lock.isHeld) runCatching { lock.acquire() }
            }
            multicastLock?.let { lock ->
                if (!lock.isHeld) runCatching { lock.acquire() }
            }
        }
    }

    private fun releaseConnectivityLocks() {
        synchronized(connectivityLock) {
            wakeLock?.let { lock ->
                if (lock.isHeld) runCatching { lock.release() }
            }
            wakeLock = null

            wifiLock?.let { lock ->
                if (lock.isHeld) runCatching { lock.release() }
            }
            wifiLock = null

            multicastLock?.let { lock ->
                if (lock.isHeld) runCatching { lock.release() }
            }
            multicastLock = null
        }
    }

    private fun ensureNotificationChannel() {
        val channel = NotificationChannel(
            CHANNEL_ID,
            L10n.t("GaleryBridge Receptor", "GaleryBridge Receiver"),
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            setSound(null, null)
            enableVibration(false)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    private fun updateNotification(contentText: String, snap: PixelVaultStore.Snapshot?) {
        if (isDestroyed) return
        val now = SystemClock.elapsedRealtime()
        val isReceiving = (snap?.receivingCount ?: 0) > 0
        var shouldPostNow = false
        var delayMs = 0L
        synchronized(notifLock) {
            val stateTransition = isReceiving != lastNotifReceiving
            val elapsed = now - lastNotifAtMs
            if (stateTransition || elapsed >= NOTIFICATION_THROTTLE_MS) {
                pendingNotifText = null
                pendingNotifSnap = null
                pendingNotifScheduled = false
                lastNotifAtMs = now
                lastNotifReceiving = isReceiving
                shouldPostNow = true
            } else {
                pendingNotifText = contentText
                pendingNotifSnap = snap
                if (!pendingNotifScheduled) {
                    pendingNotifScheduled = true
                    delayMs = (NOTIFICATION_THROTTLE_MS - elapsed).coerceAtLeast(1L)
                }
            }
        }
        if (shouldPostNow) {
            mainHandler.removeCallbacks(flushNotifRunnable)
            postNotificationNow(contentText, snap)
        } else if (delayMs > 0L) {
            mainHandler.postDelayed(flushNotifRunnable, delayMs)
        }
    }

    private fun postNotificationNow(contentText: String, snap: PixelVaultStore.Snapshot?) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        nm.notify(NOTIFICATION_ID, buildNotification(contentText, snap))
    }

    private fun buildNotification(contentText: String, snap: PixelVaultStore.Snapshot?): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentIntent = PendingIntent.getActivity(
            this,
            0,
            openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, ReceiverService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val receiving = snap?.receivingCount ?: 0
        val isReceiving = receiving > 0
        val title = if (isReceiving) {
            L10n.t("GaleryBridge · Recibiendo", "GaleryBridge · Receiving")
        } else {
            L10n.t("GaleryBridge activo", "GaleryBridge active")
        }
        val stopAction = Notification.Action.Builder(
            null,
            L10n.t("Detener", "Stop"),
            stopPendingIntent,
        ).build()

        return LiveStatusNotificationHelper.buildLiveNotification(
            context = this,
            channelId = CHANNEL_ID,
            smallIconRes = android.R.drawable.stat_sys_upload,
            title = title,
            contentText = contentText,
            contentIntent = contentIntent,
            isActiveTransfer = isReceiving,
            indeterminate = isReceiving,
            shortChipText = if (isReceiving) "↓$receiving" else null,
            subText = if (isReceiving) {
                L10n.t("$receiving en curso", "$receiving active")
            } else {
                null
            },
            action = stopAction,
        )
    }
}
