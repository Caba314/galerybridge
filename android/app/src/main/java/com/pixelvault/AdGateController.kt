package com.pixelvault

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.provider.Settings
import com.google.android.gms.ads.AdRequest
import com.google.android.gms.ads.LoadAdError
import com.google.android.gms.ads.MobileAds
import com.google.android.gms.ads.appopen.AppOpenAd
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Coordinates Free vs Pro gating and optional Free-tier Google AdMob App Open Ads.
 *
 * Security & policy compliance:
 * - Pro status requires BOTH a non-blank Relay token AND server-side verification (`pro_verified`),
 *   which is set only on HTTP 200 from `/v1/license/status` or WebSocket 101 from `/v1/tunnel/register`,
 *   and cleared immediately on HTTP 401/403 Unauthorized/Forbidden.
 * - Free users cannot use 24/7 background WakeLocks, boot auto-start, or Relay E2EE tunnels;
 *   both devices must remain awake and open on local Wi-Fi during backups.
 * - App Open Ads run ONLY for Free users, at most once every 30 minutes, NEVER on app exit.
 */
object AdGateController {
    private const val PREFS_NAME = "galerybridge_ad_gate"
    private const val KEY_LAST_SHOWN_MS = "last_app_open_ad_ms"
    private const val KEY_PRO_VERIFIED = "pro_verified"
    private const val KEY_PRO_VERIFIED_TOKEN = "pro_verified_token"
    private const val KEY_PRO_EMAIL = "pro_email"
    private const val MIN_INTERVAL_MS = 30L * 60L * 1000L // 30 minutes

    const val ADMOB_APP_OPEN_AD_UNIT_ID: String = "ca-app-pub-7554499920099394/3875622550"

    private val sdkInitialized = AtomicBoolean(false)
    private val isLoading = AtomicBoolean(false)

    @SuppressLint("HardwareIds")
    fun persistentDeviceFingerprint(context: Context, fallbackId: String): String {
        val raw = runCatching {
            Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID)
        }.getOrNull().orEmpty().ifBlank { fallbackId }
        val digest = MessageDigest.getInstance("SHA-256").digest(raw.toByteArray(Charsets.UTF_8))
        return "and-" + digest.take(12).joinToString("") { "%02x".format(it) }
    }

    fun setProVerified(context: Context, token: String, verified: Boolean, email: String? = null) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val editor = prefs.edit()
            .putBoolean(KEY_PRO_VERIFIED, verified)
            .putString(KEY_PRO_VERIFIED_TOKEN, if (verified) token.trim() else "")
        if (!verified) {
            editor.remove(KEY_PRO_EMAIL)
        } else if (!email.isNullOrBlank()) {
            editor.putString(KEY_PRO_EMAIL, email.trim())
        }
        editor.apply()
    }

    fun getProEmail(context: Context): String {
        return context.applicationContext
            .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_PRO_EMAIL, "")
            .orEmpty()
            .trim()
    }

    fun isProActive(context: Context, store: PixelVaultStore): Boolean {
        val token = store.getRelayToken().trim()
        if (token.isBlank() || !token.startsWith("GB-", ignoreCase = true)) return false
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_PRO_VERIFIED, false) &&
            prefs.getString(KEY_PRO_VERIFIED_TOKEN, "") == token
    }

    private fun hasGooglePlayServices(context: Context): Boolean {
        return runCatching {
            context.packageManager.getPackageInfo("com.google.android.gms", 0)
            true
        }.getOrDefault(false)
    }

    fun maybeShowAppOpenAd(activity: Activity, store: PixelVaultStore) {
        if (isProActive(activity, store)) return
        if (ADMOB_APP_OPEN_AD_UNIT_ID.isBlank()) return
        // Huawei HMS-only devices (EMUI / HarmonyOS without GMS) skip AdMob cleanly instead of crashing.
        if (!hasGooglePlayServices(activity.applicationContext)) return

        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        val last = prefs.getLong(KEY_LAST_SHOWN_MS, 0L)
        if (now - last < MIN_INTERVAL_MS) return

        if (sdkInitialized.compareAndSet(false, true)) {
            runCatching { MobileAds.initialize(activity.applicationContext) {} }
                .onFailure { sdkInitialized.set(false) }
        }

        if (!isLoading.compareAndSet(false, true)) return

        runCatching {
            val request = AdRequest.Builder().build()
            AppOpenAd.load(
                activity.applicationContext,
                ADMOB_APP_OPEN_AD_UNIT_ID,
                request,
                object : AppOpenAd.AppOpenAdLoadCallback() {
                    override fun onAdLoaded(ad: AppOpenAd) {
                        isLoading.set(false)
                        if (activity.isFinishing || activity.isDestroyed || isProActive(activity, store)) return
                        prefs.edit().putLong(KEY_LAST_SHOWN_MS, System.currentTimeMillis()).apply()
                        runCatching { ad.show(activity) }
                    }

                    override fun onAdFailedToLoad(error: LoadAdError) {
                        isLoading.set(false)
                    }
                },
            )
        }.onFailure {
            isLoading.set(false)
        }
    }
}
