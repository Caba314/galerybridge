package com.pixelvault.sender

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.util.concurrent.ConcurrentHashMap

data class DiscoveredPixelEndpoint(
    val serviceName: String,
    val host: String,
    val port: Int,
    val pixelId: String,
    val alias: String?,
)

class NsdPixelDiscovery(
    context: Context,
    private val onChanged: (List<DiscoveredPixelEndpoint>) -> Unit,
) {
    private val appContext = context.applicationContext
    private val nsdManager = appContext.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifiManager = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private var multicastLock: WifiManager.MulticastLock? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private val endpoints = ConcurrentHashMap<String, DiscoveredPixelEndpoint>()
    private val resolveLock = Any()
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var isResolving = false

    fun start() {
        stop()
        runCatching {
            val lock = wifiManager?.createMulticastLock("PixelVaultSenderNsd")
            lock?.setReferenceCounted(false)
            lock?.acquire()
            multicastLock = lock
        }
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                stop()
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!serviceInfo.serviceType.contains("_galerybridge")) return
                synchronized(resolveLock) {
                    resolveQueue.addLast(serviceInfo)
                }
                drainResolveQueue()
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                endpoints.entries.removeIf { it.value.serviceName == serviceInfo.serviceName }
                emit()
            }
        }
        discoveryListener = listener
        runCatching {
            nsdManager.discoverServices("_galerybridge._tcp.", NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    fun stop() {
        discoveryListener?.let { listener ->
            runCatching { nsdManager.stopServiceDiscovery(listener) }
        }
        discoveryListener = null
        synchronized(resolveLock) {
            resolveQueue.clear()
            isResolving = false
        }
        runCatching { multicastLock?.release() }
        multicastLock = null
    }

    fun currentEndpoints(): List<DiscoveredPixelEndpoint> =
        endpoints.values.sortedBy { it.alias ?: it.serviceName }

    private fun drainResolveQueue() {
        val next: NsdServiceInfo
        synchronized(resolveLock) {
            if (isResolving || discoveryListener == null) return
            next = resolveQueue.removeFirstOrNull() ?: return
            isResolving = true
        }

        val dispatched = runCatching {
            @Suppress("DEPRECATION")
            nsdManager.resolveService(next, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                    finishResolveAndContinue()
                }

                override fun onServiceResolved(info: NsdServiceInfo) {
                    try {
                        handleResolvedService(info)
                    } finally {
                        finishResolveAndContinue()
                    }
                }
            })
        }.isSuccess
        if (!dispatched) {
            finishResolveAndContinue()
        }
    }

    private fun finishResolveAndContinue() {
        synchronized(resolveLock) {
            isResolving = false
        }
        drainResolveQueue()
    }

    private fun handleResolvedService(info: NsdServiceInfo) {
        val host = formatHostAddress(info) ?: return
        val port = info.port.takeIf { it > 0 } ?: return
        val attrs = info.attributes
        val pixelId = attrs["pixelId"]?.toString(Charsets.UTF_8).orEmpty()
        val alias = attrs["alias"]?.toString(Charsets.UTF_8)?.ifBlank { null }
        val key = pixelId.ifBlank { info.serviceName }
        endpoints[key] = DiscoveredPixelEndpoint(
            serviceName = info.serviceName,
            host = host,
            port = port,
            pixelId = pixelId,
            alias = alias,
        )
        emit()
    }

    private fun formatHostAddress(info: NsdServiceInfo): String? {
        val chosen: InetAddress? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val addrs = info.hostAddresses
            addrs.firstOrNull { it is Inet4Address && !it.isLoopbackAddress }
                ?: addrs.firstOrNull { it is Inet4Address }
                ?: addrs.firstOrNull { !it.isLoopbackAddress }
                ?: addrs.firstOrNull()
        } else {
            @Suppress("DEPRECATION")
            info.host
        }
        val raw = chosen?.hostAddress?.takeIf { it.isNotBlank() } ?: return null
        return if (chosen is Inet6Address || raw.contains(':')) {
            val clean = raw.substringBefore('%').trim('[', ']')
            "[$clean]"
        } else {
            raw
        }
    }

    private fun emit() {
        onChanged(currentEndpoints())
    }
}
