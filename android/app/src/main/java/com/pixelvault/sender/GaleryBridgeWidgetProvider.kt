package com.pixelvault.sender

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import android.widget.Toast
import com.pixelvault.L10n
import com.pixelvault.MainActivity
import com.pixelvault.R

/**
 * 1-tap Home Screen widget that triggers background photo/video upload
 * directly via SenderService without opening the app UI.
 */
class GaleryBridgeWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (appWidgetId in appWidgetIds) {
            updateWidget(context, appWidgetManager, appWidgetId)
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        if (intent.action == ACTION_SYNC_NOW) {
            val store = SenderStateStore.getInstance(context)
            val creds = store.loadCredentials()
            if (creds == null) {
                Toast.makeText(
                    context,
                    L10n.t("Abre GaleryBridge para vincular tu receptor primero.", "Open GaleryBridge to pair your receiver first."),
                    Toast.LENGTH_SHORT,
                ).show()
                val launch = Intent(context, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                runCatching { context.startActivity(launch) }
                return
            }
            val started = SenderService.syncNow(context)
            if (started) {
                Toast.makeText(
                    context,
                    L10n.t("Respaldo iniciado en segundo plano", "Background backup started"),
                    Toast.LENGTH_SHORT,
                ).show()
            } else {
                val launch = Intent(context, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                }
                runCatching { context.startActivity(launch) }
            }
            refreshAll(context)
        }
    }

    companion object {
        const val ACTION_SYNC_NOW = "com.pixelvault.action.WIDGET_SYNC_NOW"

        fun refreshAll(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val ids = mgr.getAppWidgetIds(ComponentName(context, GaleryBridgeWidgetProvider::class.java))
            for (id in ids) {
                updateWidget(context, mgr, id)
            }
        }

        private fun updateWidget(context: Context, mgr: AppWidgetManager, widgetId: Int) {
            val views = RemoteViews(context.packageName, R.layout.widget_quick_backup)
            val store = SenderStateStore.getInstance(context)
            val status = store.liveStatus
            val paired = store.loadCredentials() != null

            val subtitle = when {
                !paired -> L10n.t("Sin receptor vinculado", "No receiver paired")
                status.isSyncing -> L10n.t("Subiendo en segundo plano...", "Uploading in background...")
                status.pendingCount > 0 -> L10n.t("${status.pendingCount} pendientes", "${status.pendingCount} pending")
                else -> L10n.t("Galería al día", "Gallery up to date")
            }

            views.setTextViewText(R.id.widget_title, "GaleryBridge")
            views.setTextViewText(R.id.widget_subtitle, subtitle)
            views.setTextViewText(
                R.id.widget_action_btn,
                L10n.t("Respaldar", "Back up"),
            )

            val syncIntent = Intent(context, GaleryBridgeWidgetProvider::class.java).apply {
                action = ACTION_SYNC_NOW
            }
            val syncPi = PendingIntent.getBroadcast(
                context,
                1001,
                syncIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            views.setOnClickPendingIntent(R.id.widget_action_btn, syncPi)

            val openIntent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            }
            val openPi = PendingIntent.getActivity(
                context,
                1002,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            views.setOnClickPendingIntent(R.id.widget_root, openPi)

            mgr.updateAppWidget(widgetId, views)
        }
    }
}
