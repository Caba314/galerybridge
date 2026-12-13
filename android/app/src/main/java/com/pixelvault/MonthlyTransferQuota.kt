package com.pixelvault

import android.content.Context
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * Enforces the 45 GB/month transfer cap per receiver across both Free and Pro plans.
 * Direct transfers arriving over Tailscale (100.64.0.0/10 or fd7a:115c:a1e0::/48)
 * are exempt so users can expand their monthly limit via Tailscale.
 */
object MonthlyTransferQuota {
    const val MONTHLY_LIMIT_BYTES: Long = 45L * 1024L * 1024L * 1024L // 45 GiB

    private const val PREFS_NAME = "galerybridge_monthly_quota"
    private const val KEY_MONTH = "month_ym"
    private const val KEY_USED_BYTES = "used_bytes"

    private fun currentUtcMonth(): String {
        val fmt = SimpleDateFormat("yyyy-MM", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date())
    }

    @Synchronized
    fun usedBytes(context: Context): Long {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val ym = currentUtcMonth()
        val storedMonth = prefs.getString(KEY_MONTH, null)
        if (storedMonth != ym) {
            prefs.edit()
                .putString(KEY_MONTH, ym)
                .putLong(KEY_USED_BYTES, 0L)
                .apply()
            return 0L
        }
        return prefs.getLong(KEY_USED_BYTES, 0L).coerceAtLeast(0L)
    }

    @Synchronized
    fun isExceeded(context: Context): Boolean {
        return usedBytes(context) >= MONTHLY_LIMIT_BYTES
    }

    @Synchronized
    fun wouldExceed(context: Context, incomingBytes: Long): Boolean {
        val used = usedBytes(context)
        val add = incomingBytes.coerceAtLeast(0L)
        return used >= MONTHLY_LIMIT_BYTES || (used + add) > MONTHLY_LIMIT_BYTES
    }

    @Synchronized
    fun addBytes(context: Context, bytes: Long): Long {
        if (bytes <= 0L) return usedBytes(context)
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val ym = currentUtcMonth()
        val current = if (prefs.getString(KEY_MONTH, null) == ym) {
            prefs.getLong(KEY_USED_BYTES, 0L).coerceAtLeast(0L)
        } else {
            0L
        }
        val updated = current + bytes
        prefs.edit()
            .putString(KEY_MONTH, ym)
            .putLong(KEY_USED_BYTES, updated)
            .apply()
        return updated
    }

    /**
     * Returns true when [addr] belongs to a Tailscale mesh network:
     * - IPv4 CGNAT range 100.64.0.0/10 (100.64.0.0 – 100.127.255.255)
     * - IPv6 Tailscale ULA range fd7a:115c:a1e0::/48
     */
    fun isTailscaleAddress(addr: InetAddress?): Boolean {
        if (addr == null) return false
        val b = addr.address ?: return false
        return when (addr) {
            is Inet4Address -> {
                b.size == 4 &&
                    (b[0].toInt() and 0xFF) == 100 &&
                    (b[1].toInt() and 0xC0) == 64
            }
            is Inet6Address -> {
                b.size == 16 &&
                    (b[0].toInt() and 0xFF) == 0xFD &&
                    (b[1].toInt() and 0xFF) == 0x7A &&
                    (b[2].toInt() and 0xFF) == 0x11 &&
                    (b[3].toInt() and 0xFF) == 0x5C &&
                    (b[4].toInt() and 0xFF) == 0xA1 &&
                    (b[5].toInt() and 0xFF) == 0xE0
            }
            else -> false
        }
    }
}
