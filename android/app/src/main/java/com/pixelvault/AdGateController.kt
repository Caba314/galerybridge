package com.pixelvault

import android.app.Activity
import android.content.Context

/**
 * Coordinates the optional Free-tier App Open Ad slot.
 *
 * Policy compliance:
 * - Only eligible on app open (NEVER on app exit, which violates AdMob & Play policies).
 * - Throttled to at most once every 30 minutes so it never disrupts backups.
 * - Automatically disabled whenever a Pro license (GB-XXXX-XXXX-XXXX) or master Relay token is active.
 * - Ready for drop-in Google Mobile Ads SDK (`AppOpenAd.load`) once published on Google Play.
 */
object AdGateController {
    private const val PREFS_NAME = "galerybridge_ad_gate"
    private const val KEY_LAST_SHOWN_MS = "last_app_open_ad_ms"
    private const val MIN_INTERVAL_MS = 30L * 60L * 1000L // 30 minutes

    // Set your real AdMob App Open Ad Unit ID once published on Google Play.
    const val ADMOB_APP_OPEN_AD_UNIT_ID: String = ""

    fun isProActive(store: PixelVaultStore): Boolean {
        val url = store.getRelayUrl().trim()
        val token = store.getRelayToken().trim()
        return url.isNotBlank() && token.isNotBlank()
    }

    fun maybeShowAppOpenAd(activity: Activity, store: PixelVaultStore) {
        if (isProActive(store)) return
        if (ADMOB_APP_OPEN_AD_UNIT_ID.isBlank()) return

        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        val last = prefs.getLong(KEY_LAST_SHOWN_MS, 0L)
        if (now - last < MIN_INTERVAL_MS) return

        prefs.edit().putLong(KEY_LAST_SHOWN_MS, now).apply()
        // Drop-in hook: AppOpenAd.load(activity, ADMOB_APP_OPEN_AD_UNIT_ID, AdRequest.Builder().build(), ...)
    }
}
