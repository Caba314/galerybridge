package com.pixelvault

import android.Manifest
import android.app.ForegroundServiceStartNotAllowedException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.UserManager
import android.util.Log

/**
 * Restarts PixelVault's foreground receiver and 15-day retention cleanup after reboot,
 * user unlock, charger connection, or app upgrade — completely standalone without a Mac/ADB.
 */
class BootReceiver : BroadcastReceiver() {

    companion object {
        private const val TAG = "PixelVaultBoot"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val supported = action == Intent.ACTION_BOOT_COMPLETED ||
            action == Intent.ACTION_LOCKED_BOOT_COMPLETED ||
            action == Intent.ACTION_USER_UNLOCKED ||
            action == Intent.ACTION_POWER_CONNECTED ||
            action == Intent.ACTION_MY_PACKAGE_REPLACED
        if (!supported) return

        // Android 15 (API 35+) prohibits starting dataSync foreground services from BOOT_COMPLETED.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM &&
            (action == Intent.ACTION_BOOT_COMPLETED || action == Intent.ACTION_LOCKED_BOOT_COMPLETED)
        ) {
            Log.i(TAG, "Skipping dataSync FGS start from $action on Android 15+ (prohibited by OS)")
            return
        }

        val userUnlocked = runCatching {
            (context.getSystemService(Context.USER_SERVICE) as? UserManager)?.isUserUnlocked ?: true
        }.getOrDefault(true)
        if (!userUnlocked) {
            // Wait until ACTION_USER_UNLOCKED / ACTION_USER_PRESENT when credential-encrypted storage is ready.
            return
        }

        when (DeviceRoleStore.getRole(context)) {
            AppRole.RECEIVER -> {
                if (DeviceRoleStore.isReceiverManuallyStopped(context)) return
                if (!AdGateController.isProActive(context, PixelVaultStore.getInstance(context))) {
                    Log.i(TAG, "Skipping background auto-start in Free tier (requires Pro)")
                    return
                }
                val hasStoragePermission = Build.VERSION.SDK_INT > Build.VERSION_CODES.Q ||
                    context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                    PackageManager.PERMISSION_GRANTED
                if (!hasStoragePermission) return

                startServiceSafely(action) {
                    val serviceIntent = Intent(context, ReceiverService::class.java).apply {
                        this.action = ReceiverService.ACTION_START
                    }
                    context.startForegroundService(serviceIntent)
                }
            }
            AppRole.SENDER -> {
                val senderStore = com.pixelvault.sender.SenderStateStore.getInstance(context)
                if (senderStore.loadCredentials() != null && senderStore.autoSyncEnabled) {
                    startServiceSafely(action) {
                        com.pixelvault.sender.SenderService.start(context)
                    }
                }
            }
            null -> Unit
        }
    }

    private inline fun startServiceSafely(action: String, block: () -> Unit) {
        try {
            block()
        } catch (e: Exception) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                e is ForegroundServiceStartNotAllowedException
            ) {
                Log.w(TAG, "Foreground service start not allowed for $action: ${e.message}")
            } else {
                Log.w(TAG, "Unable to start foreground service for $action: ${e.message}")
            }
        }
    }
}
