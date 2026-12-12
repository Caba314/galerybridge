package com.pixelvault

import android.app.Notification
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import android.os.Bundle
import com.pixelvault.ui.OledGlassUi

/**
 * Cross-OEM Android Live Activity / Dynamic Island helper.
 *
 * Uses Android's standard ongoing CATEGORY_PROGRESS foreground notification enhanced with:
 * - Android 16 (API 36) Live Updates promotion (`android.requestPromotedOngoing` + `shortCriticalText`)
 *   for Google Pixel, Samsung One UI 8 (Now Bar), Xiaomi HyperOS 3 (Super Island), and OPPO/OnePlus ColorOS 16.
 * - Android 12–15 `FOREGROUND_SERVICE_IMMEDIATE` + public Lock Screen progress cards for
 *   Samsung One UI 7 (Now Bar), Xiaomi HyperOS 2, OPPO Live Alerts, Huawei Live Window, and stock Android.
 */
object LiveStatusNotificationHelper {

    fun buildLiveNotification(
        context: Context,
        channelId: String,
        smallIconRes: Int,
        title: String,
        contentText: String,
        contentIntent: PendingIntent,
        isActiveTransfer: Boolean = false,
        progressCurrent: Int = 0,
        progressMax: Int = 0,
        indeterminate: Boolean = false,
        shortChipText: String? = null,
        subText: String? = null,
        action: Notification.Action? = null,
    ): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }

        builder
            .setSmallIcon(smallIconRes)
            .setContentTitle(title)
            .setContentText(contentText)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setColor(OledGlassUi.ACCENT_CYAN)

        if (action != null) {
            builder.addAction(action)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }

        if (isActiveTransfer) {
            builder
                .setCategory(Notification.CATEGORY_PROGRESS)
                .setShowWhen(false)
            if (indeterminate) {
                builder.setProgress(0, 0, true)
            } else if (progressMax > 0) {
                builder.setProgress(progressMax, progressCurrent.coerceIn(0, progressMax), false)
            }
            if (!subText.isNullOrBlank()) {
                builder.setSubText(subText)
            }
            applyLiveUpdatePromotion(builder, shortChipText)
        } else {
            builder
                .setCategory(Notification.CATEGORY_SERVICE)
                .setProgress(0, 0, false)
            if (!subText.isNullOrBlank()) {
                builder.setSubText(subText)
            }
        }

        return builder.build()
    }

    /**
     * Opts into Android 16 (API 36+) Live Updates / status-bar live chip via extras + reflection
     * so we stay compatible with compileSdk 35 while lighting up Pixel, Samsung Now Bar,
     * Xiaomi HyperOS Super Island, and OPPO/OnePlus Live Alerts on Android 16+.
     */
    private fun applyLiveUpdatePromotion(builder: Notification.Builder, shortChipText: String?) {
        val extras = Bundle()
        extras.putBoolean("android.requestPromotedOngoing", true)
        runCatching {
            val method = Notification.Builder::class.java.getMethod(
                "setRequestPromotedOngoing",
                Boolean::class.javaPrimitiveType,
            )
            method.invoke(builder, true)
        }
        if (!shortChipText.isNullOrBlank()) {
            val trimmed = shortChipText.take(7)
            extras.putString("android.shortCriticalText", trimmed)
            // Invoke Notification.Builder#setShortCriticalText(String) on Android 16+ if available.
            runCatching {
                val method = Notification.Builder::class.java.getMethod(
                    "setShortCriticalText",
                    String::class.java,
                )
                method.invoke(builder, trimmed)
            }
        }
        builder.addExtras(extras)
    }
}
