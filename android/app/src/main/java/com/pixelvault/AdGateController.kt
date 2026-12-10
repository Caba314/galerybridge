package com.pixelvault

import android.app.Activity
import android.content.Context
import com.google.android.gms.ads.AdRequest
import com.google.android.gms.ads.LoadAdError
import com.google.android.gms.ads.MobileAds
import com.google.android.gms.ads.appopen.AppOpenAd
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Coordinates the optional Free-tier Google AdMob App Open Ad.
 *
 * Policy & privacy compliance:
 * - Only runs for Free-tier users; Pro users (valid GB- license or master token) never initialize MobileAds.
 * - Only eligible on app open (NEVER on app exit, complying with AdMob & Google Play policies).
 * - Throttled to at most once every 30 minutes so it never disrupts backups.
 */
object AdGateController {
    private const val PREFS_NAME = "galerybridge_ad_gate"
    private const val KEY_LAST_SHOWN_MS = "last_app_open_ad_ms"
    private const val MIN_INTERVAL_MS = 30L * 60L * 1000L // 30 minutes

    // Replace with your real AdMob App Open Ad Unit ID (ca-app-pub-7554499920099394/XXXXXXXXXX)
    // once created in AdMob -> Bloques de anuncios -> Apertura de app.
    // Leaving blank keeps ads silent until your real Ad Unit ID is set.
    const val ADMOB_APP_OPEN_AD_UNIT_ID: String = "ca-app-pub-7554499920099394/3875622550"

    private val sdkInitialized = AtomicBoolean(false)
    private val isLoading = AtomicBoolean(false)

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

        if (sdkInitialized.compareAndSet(false, true)) {
            runCatching { MobileAds.initialize(activity.applicationContext) {} }
        }

        if (!isLoading.compareAndSet(false, true)) return

        val request = AdRequest.Builder().build()
        AppOpenAd.load(
            activity.applicationContext,
            ADMOB_APP_OPEN_AD_UNIT_ID,
            request,
            object : AppOpenAd.AppOpenAdLoadCallback() {
                override fun onAdLoaded(ad: AppOpenAd) {
                    isLoading.set(false)
                    if (activity.isFinishing || activity.isDestroyed || isProActive(store)) return
                    prefs.edit().putLong(KEY_LAST_SHOWN_MS, System.currentTimeMillis()).apply()
                    ad.show(activity)
                }

                override fun onAdFailedToLoad(error: LoadAdError) {
                    isLoading.set(false)
                }
            },
        )
    }
}
