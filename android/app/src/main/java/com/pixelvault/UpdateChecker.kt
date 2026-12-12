package com.pixelvault

import android.content.Context
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

object UpdateChecker {

    // Set to false once GaleryBridge is distributed via Google Play Store.
    const val ENABLED = true

    private const val RELEASES_API_URL =
        "https://api.github.com/repos/Caba314/galerybridge/releases/latest"
    private const val PREFS_NAME = "galerybridge_update_prefs"
    private const val KEY_LAST_CHECK_MS = "last_check_ms"
    private const val KEY_DISMISSED_VERSION = "dismissed_version"
    private const val CHECK_COOLDOWN_MS = 6L * 60L * 60L * 1000L // 6 hours

    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val isChecking = AtomicBoolean(false)

    data class UpdateInfo(
        val currentVersion: String,
        val latestVersion: String,
        val tagName: String,
        val downloadUrl: String,
        val releasePageUrl: String,
        val releaseNotes: String,
    )

    fun checkForUpdate(
        context: Context,
        force: Boolean = false,
        onUpdateAvailable: (UpdateInfo) -> Unit,
    ) {
        if (!ENABLED) return
        val appContext = context.applicationContext
        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        if (!force) {
            val lastCheck = prefs.getLong(KEY_LAST_CHECK_MS, 0L)
            if (now - lastCheck < CHECK_COOLDOWN_MS) return
        }
        if (!isChecking.compareAndSet(false, true)) return

        val currentVersion = getInstalledVersionName(appContext)
        val submitted = runCatching {
            executor.execute {
                var connection: HttpURLConnection? = null
                try {
                    connection = (URL(RELEASES_API_URL).openConnection() as HttpURLConnection).apply {
                        requestMethod = "GET"
                        connectTimeout = 5000
                        readTimeout = 5000
                        setRequestProperty("Accept", "application/vnd.github+json")
                        setRequestProperty("User-Agent", "GaleryBridge-Android/$currentVersion")
                    }
                    val code = connection.responseCode
                    if (code != 200) {
                        return@execute
                    }
                    val body = connection.inputStream.bufferedReader().use { it.readText() }

                    prefs.edit().putLong(KEY_LAST_CHECK_MS, System.currentTimeMillis()).apply()

                    val json = JSONObject(body)
                    if (json.optBoolean("draft", false) || json.optBoolean("prerelease", false)) {
                        return@execute
                    }
                    val tagName = json.optString("tag_name", "").trim()
                    val latestVersion = normalizeVersion(tagName)
                    if (latestVersion.isBlank() || !isNewerVersion(latestVersion, currentVersion)) {
                        return@execute
                    }

                    if (!force) {
                        val dismissed = prefs.getString(KEY_DISMISSED_VERSION, null)
                        if (dismissed == latestVersion) return@execute
                    }

                    val releasePageUrl = json.optString(
                        "html_url",
                        "https://github.com/Caba314/galerybridge/releases/latest",
                    ).trim()
                    var apkUrl: String? = null
                    val assets = json.optJSONArray("assets")
                    if (assets != null) {
                        for (i in 0 until assets.length()) {
                            val asset = assets.optJSONObject(i) ?: continue
                            val name = asset.optString("name", "")
                            if (name.endsWith(".apk", ignoreCase = true)) {
                                val url = asset.optString("browser_download_url", "").trim()
                                if (url.startsWith("https://")) {
                                    apkUrl = url
                                    break
                                }
                            }
                        }
                    }

                    val rawNotes = json.optString("body", "").trim()
                    val info = UpdateInfo(
                        currentVersion = currentVersion,
                        latestVersion = latestVersion,
                        tagName = tagName.ifBlank { "v$latestVersion" },
                        downloadUrl = apkUrl ?: releasePageUrl,
                        releasePageUrl = releasePageUrl,
                        releaseNotes = summarizeNotes(rawNotes),
                    )
                    mainHandler.post { onUpdateAvailable(info) }
                } catch (_: Exception) {
                    // Silent fail when offline or rate-limited.
                } finally {
                    runCatching { connection?.disconnect() }
                    isChecking.set(false)
                }
            }
        }.isSuccess
        if (!submitted) {
            isChecking.set(false)
        }
    }

    fun dismissVersion(context: Context, version: String) {
        context.applicationContext
            .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_DISMISSED_VERSION, normalizeVersion(version))
            .apply()
    }

    @Suppress("DEPRECATION")
    fun getInstalledVersionName(context: Context): String {
        return try {
            val info = context.packageManager.getPackageInfo(context.packageName, 0)
            normalizeVersion(info.versionName ?: "1.0.0")
        } catch (_: Exception) {
            "1.0.0"
        }
    }

    private fun normalizeVersion(raw: String): String {
        return raw.trim().removePrefix("v").removePrefix("V").substringBefore("-").substringBefore("+")
    }

    internal fun isNewerVersion(remote: String, current: String): Boolean {
        val r = normalizeVersion(remote).split(".").map { it.toIntOrNull() ?: 0 }
        val c = normalizeVersion(current).split(".").map { it.toIntOrNull() ?: 0 }
        val maxLen = maxOf(r.size, c.size)
        for (i in 0 until maxLen) {
            val rv = r.getOrElse(i) { 0 }
            val cv = c.getOrElse(i) { 0 }
            if (rv != cv) return rv > cv
        }
        return false
    }

    private fun summarizeNotes(raw: String): String {
        if (raw.isBlank()) return ""
        val clean = raw
            .replace(Regex("(?m)^#+\\s*"), "")
            .replace("**", "")
            .replace("`", "")
            .lines()
            .map { it.trim() }
            .filter { it.isNotBlank() }
            .take(5)
            .joinToString("\n")
        return if (clean.length > 260) clean.take(257) + "..." else clean
    }
}
