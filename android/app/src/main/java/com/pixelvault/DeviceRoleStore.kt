package com.pixelvault

import android.content.Context
import android.os.Build

enum class AppRole(val wireValue: String) {
    RECEIVER("receiver"),
    SENDER("sender"),
    ;

    companion object {
        fun fromWire(raw: String?): AppRole? = when (raw?.lowercase()) {
            RECEIVER.wireValue -> RECEIVER
            SENDER.wireValue -> SENDER
            else -> null
        }
    }
}

/**
 * Persists whether this Android device acts as the Pixel 1 receiver or as an Android sender.
 * Automatically preserves RECEIVER mode for existing paired Pixel installations.
 */
object DeviceRoleStore {
    private const val PREFS_NAME = "pixelvault_role_prefs"
    private const val KEY_DEVICE_ROLE = "device_role"
    private const val KEY_RECEIVER_MANUALLY_STOPPED = "receiver_manually_stopped"

    fun isPixelOriginalDevice(): Boolean {
        val device = Build.DEVICE.orEmpty().lowercase()
        val product = Build.PRODUCT.orEmpty().lowercase()
        return device == "sailfish" ||
            device == "marlin" ||
            product.contains("sailfish") ||
            product.contains("marlin")
    }

    fun getRole(context: Context): AppRole? {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val stored = AppRole.fromWire(prefs.getString(KEY_DEVICE_ROLE, null))
        if (stored != null) return stored

        // Seamless upgrade for existing paired Pixel 1 receivers without interrupting service.
        val hasExistingReceiverPairing = runCatching {
            PixelVaultStore.getInstance(context.applicationContext)
                .getSnapshot()
                .pairedDevices
                .isNotEmpty()
        }.getOrDefault(false)

        if (hasExistingReceiverPairing) {
            setRole(context, AppRole.RECEIVER)
            return AppRole.RECEIVER
        }
        return null
    }

    fun setRole(context: Context, role: AppRole) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putString(KEY_DEVICE_ROLE, role.wireValue).apply()
    }

    private const val KEY_ONBOARDING_COMPLETED = "onboarding_cards_completed_v1"

    fun hasCompletedOnboarding(context: Context): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (prefs.getBoolean(KEY_ONBOARDING_COMPLETED, false)) return true
        return getRole(context) != null
    }

    fun setOnboardingCompleted(context: Context, completed: Boolean) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_ONBOARDING_COMPLETED, completed).apply()
    }

    fun isReceiverManuallyStopped(context: Context): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_RECEIVER_MANUALLY_STOPPED, false)
    }

    fun setReceiverManuallyStopped(context: Context, stopped: Boolean) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_RECEIVER_MANUALLY_STOPPED, stopped).apply()
    }
}
