package com.pixelvault.sender

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class PairingCredentials(
    val deviceId: String,
    val accessToken: String,
    val pixelId: String,
    val tlsFingerprintHex: String,
    val lanHost: String?,
    val lanPort: Int?,
    val remoteHost: String,
    val remotePort: Int,
    val pixelAlias: String?,
    val folderName: String?,
    val deviceName: String,
    val relayBaseUrl: String? = null,
    val e2eeKeyHex: String? = null,
)

data class RecentSenderUpload(
    val filename: String,
    val byteCount: Long,
    val uploadedAtMs: Long,
)

data class SenderLiveStatus(
    val isSyncing: Boolean = false,
    val statusText: String = "Listo",
    val lastError: String? = null,
    val pendingCount: Int = 0,
    val completedCount: Int = 0,
    val currentFile: String? = null,
    val activeRoute: String? = null,
    val recentUploads: List<RecentSenderUpload> = emptyList(),
)

class SenderStateStore private constructor(context: Context) {
    companion object {
        private const val TAG = "PixelVaultSenderStore"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val CREDENTIALS_KEY_ALIAS = "pixelvault_sender_cred_aes"
        private const val KEY_CREDENTIALS_ENC = "credentials_enc_v1"
        private const val KEY_CREDENTIALS_LEGACY = "credentials_json"
        private const val LEGACY_COMPLETED_PREFS = "pixelvault_sender_completed"
        private const val DB_NAME = "pixelvault_sender.db"
        private const val DB_VERSION = 1

        @Volatile
        private var instance: SenderStateStore? = null

        fun getInstance(context: Context): SenderStateStore {
            return instance ?: synchronized(this) {
                instance ?: SenderStateStore(context.applicationContext).also { instance = it }
            }
        }
    }

    private val appContext = context.applicationContext
    private val prefs = context.getSharedPreferences("pixelvault_sender_prefs", Context.MODE_PRIVATE)
    private val dbHelper = SenderDbHelper(context)
    private val dbLock = Any()

    @Volatile
    private var cachedCompletedCount: Int = 0

    @Volatile
    var liveStatus: SenderLiveStatus
        private set

    private val listeners = mutableSetOf<() -> Unit>()
    private val statusLock = Any()

    init {
        migrateLegacyCompletedIfNeeded(context)
        cachedCompletedCount = queryCompletedCount()
        liveStatus = SenderLiveStatus(
            completedCount = cachedCompletedCount,
            recentUploads = loadRecentUploads(),
        )
    }

    fun addListener(listener: () -> Unit) {
        synchronized(listeners) { listeners.add(listener) }
        listener.invoke()
    }

    fun removeListener(listener: () -> Unit) {
        synchronized(listeners) { listeners.remove(listener) }
    }

    fun updateLiveStatus(transform: (SenderLiveStatus) -> SenderLiveStatus) {
        synchronized(statusLock) {
            liveStatus = transform(liveStatus)
        }
        val snapshot = synchronized(listeners) { listeners.toList() }
        snapshot.forEach { it.invoke() }
    }

    var autoSyncEnabled: Boolean
        get() = prefs.getBoolean("auto_sync_enabled", true)
        set(value) {
            prefs.edit().putBoolean("auto_sync_enabled", value).apply()
            updateLiveStatus { it }
        }

    var includeVideos: Boolean
        get() = prefs.getBoolean("include_videos", true)
        set(value) {
            prefs.edit().putBoolean("include_videos", value).apply()
            updateLiveStatus { it }
        }

    var skipScreenshots: Boolean
        get() = prefs.getBoolean("skip_screenshots", false)
        set(value) {
            prefs.edit().putBoolean("skip_screenshots", value).apply()
            updateLiveStatus { it }
        }

    var allowCellularSync: Boolean
        get() = prefs.getBoolean("allow_cellular_sync", true)
        set(value) {
            prefs.edit().putBoolean("allow_cellular_sync", value).apply()
            updateLiveStatus { it }
        }

    var lastMonthlyUsedBytes: Long
        get() = prefs.getLong("last_monthly_used_bytes", 0L).coerceAtLeast(0L)
        set(value) {
            prefs.edit().putLong("last_monthly_used_bytes", value.coerceAtLeast(0L)).apply()
        }

    var lastMonthlyLimitBytes: Long
        get() = prefs.getLong("last_monthly_limit_bytes", com.pixelvault.MonthlyTransferQuota.MONTHLY_LIMIT_BYTES)
            .takeIf { it > 0L } ?: com.pixelvault.MonthlyTransferQuota.MONTHLY_LIMIT_BYTES
        set(value) {
            if (value > 0L) prefs.edit().putLong("last_monthly_limit_bytes", value).apply()
        }

    var lastReceiverRetentionDays: Int
        get() = prefs.getInt("last_receiver_retention_days", 2).coerceIn(1, 90)
        set(value) {
            prefs.edit().putInt("last_receiver_retention_days", value.coerceIn(1, 90)).apply()
        }

    fun loadCredentials(): PairingCredentials? {
        val raw = decryptStoredCredentials() ?: run {
            val legacy = prefs.getString(KEY_CREDENTIALS_LEGACY, null)
            if (legacy != null) {
                val parsed = parseCredentialsJson(legacy)
                if (parsed != null) {
                    runCatching { saveCredentials(parsed) }
                        .onFailure { Log.e(TAG, "Failed to migrate legacy credentials to encrypted storage", it) }
                }
                return parsed
            }
            return null
        }
        return parseCredentialsJson(raw)
    }

    fun saveCredentials(creds: PairingCredentials) {
        val j = JSONObject()
            .put("deviceId", creds.deviceId)
            .put("accessToken", creds.accessToken)
            .put("pixelId", creds.pixelId)
            .put("tlsFingerprintHex", creds.tlsFingerprintHex)
            .put("lanHost", creds.lanHost ?: "")
            .put("lanPort", creds.lanPort ?: 0)
            .put("remoteHost", creds.remoteHost)
            .put("remotePort", creds.remotePort)
            .put("pixelAlias", creds.pixelAlias ?: "")
            .put("folderName", creds.folderName ?: "")
            .put("deviceName", creds.deviceName)
            .put("relayBaseUrl", creds.relayBaseUrl ?: "")
            .put("e2eeKeyHex", creds.e2eeKeyHex ?: "")
        val encrypted = encryptString(j.toString())
        if (encrypted == null) {
            Log.e(TAG, "encryptString() returned null; refusing to persist plaintext credentials")
            throw IllegalStateException("No se pudieron cifrar las credenciales en AndroidKeyStore")
        }
        prefs.edit()
            .putString(KEY_CREDENTIALS_ENC, encrypted)
            .remove(KEY_CREDENTIALS_LEGACY)
            .apply()
        updateLiveStatus { it }
        runCatching { GaleryBridgeWidgetProvider.refreshAll(appContext) }
    }

    fun clearPairing() {
        prefs.edit()
            .remove(KEY_CREDENTIALS_ENC)
            .remove(KEY_CREDENTIALS_LEGACY)
            .remove("recent_uploads_json")
            .apply()
        synchronized(dbLock) {
            dbHelper.writableDatabase.delete("completed_media", null, null)
            cachedCompletedCount = 0
        }
        updateLiveStatus {
            it.copy(
                isSyncing = false,
                statusText = "Sin vincular",
                lastError = null,
                pendingCount = 0,
                completedCount = 0,
                currentFile = null,
                activeRoute = null,
                recentUploads = emptyList(),
            )
        }
        runCatching { GaleryBridgeWidgetProvider.refreshAll(appContext) }
    }

    fun isMediaCompleted(assetKey: String): Boolean {
        return dbHelper.readableDatabase.rawQuery(
            "SELECT 1 FROM completed_media WHERE media_key = ? LIMIT 1",
            arrayOf(assetKey),
        ).use { it.moveToFirst() }
    }

    fun markMediaCompleted(assetKey: String, sha256: String, filename: String, byteCount: Long) {
        val now = System.currentTimeMillis()
        val total = synchronized(dbLock) {
            val db = dbHelper.writableDatabase
            val values = ContentValues().apply {
                put("media_key", assetKey)
                put("transfer_id", sha256)
                put("completed_at_ms", now)
            }
            val rowId = db.insertWithOnConflict(
                "completed_media",
                null,
                values,
                SQLiteDatabase.CONFLICT_IGNORE,
            )
            if (rowId != -1L) {
                cachedCompletedCount += 1
            } else {
                db.update(
                    "completed_media",
                    ContentValues().apply {
                        put("transfer_id", sha256)
                        put("completed_at_ms", now)
                    },
                    "media_key = ?",
                    arrayOf(assetKey),
                )
            }
            cachedCompletedCount
        }
        val updatedRecent = (listOf(RecentSenderUpload(filename, byteCount, now)) + loadRecentUploads())
            .take(30)
        saveRecentUploads(updatedRecent)
        updateLiveStatus { it.copy(completedCount = total, recentUploads = updatedRecent) }
    }

    fun completedCount(): Int = cachedCompletedCount

    fun resetCompletedHistory() {
        synchronized(dbLock) {
            dbHelper.writableDatabase.delete("completed_media", null, null)
            cachedCompletedCount = 0
        }
        prefs.edit().remove("recent_uploads_json").apply()
        updateLiveStatus {
            it.copy(
                completedCount = 0,
                pendingCount = 0,
                statusText = "Historial reiniciado",
                recentUploads = emptyList(),
            )
        }
    }

    private fun migrateLegacyCompletedIfNeeded(context: Context) {
        synchronized(dbLock) {
            val legacyPrefs = context.getSharedPreferences(LEGACY_COMPLETED_PREFS, Context.MODE_PRIVATE)
            val entries = legacyPrefs.all
            if (entries.isEmpty()) return
            val now = System.currentTimeMillis()
            val db = dbHelper.writableDatabase
            db.beginTransaction()
            try {
                for ((key, value) in entries) {
                    if (key.isNullOrBlank()) continue
                    val values = ContentValues().apply {
                        put("media_key", key)
                        put("transfer_id", value?.toString().orEmpty())
                        put("completed_at_ms", now)
                    }
                    db.insertWithOnConflict(
                        "completed_media",
                        null,
                        values,
                        SQLiteDatabase.CONFLICT_IGNORE,
                    )
                }
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
            legacyPrefs.edit().clear().commit()
        }
    }

    private fun queryCompletedCount(): Int {
        return dbHelper.readableDatabase.rawQuery(
            "SELECT COUNT(*) FROM completed_media",
            null,
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }
    }

    private fun parseCredentialsJson(raw: String): PairingCredentials? {
        return runCatching {
            val j = JSONObject(raw)
            val accessToken = j.optString("accessToken", "")
            val pixelId = j.optString("pixelId", "")
            val fp = j.optString("tlsFingerprintHex", "")
            if (accessToken.isBlank() || pixelId.isBlank() || fp.isBlank()) return null
            PairingCredentials(
                deviceId = j.optString("deviceId", ""),
                accessToken = accessToken,
                pixelId = pixelId,
                tlsFingerprintHex = fp,
                lanHost = j.optString("lanHost", "").ifBlank { null },
                lanPort = j.optInt("lanPort", 0).takeIf { it > 0 },
                remoteHost = j.optString("remoteHost", ""),
                remotePort = j.optInt("remotePort", 8443).takeIf { it > 0 } ?: 8443,
                pixelAlias = j.optString("pixelAlias", "").ifBlank { null },
                folderName = j.optString("folderName", "").ifBlank { null },
                deviceName = j.optString("deviceName", Build.MODEL ?: "Android"),
                relayBaseUrl = j.optString("relayBaseUrl", "").ifBlank { null },
                e2eeKeyHex = j.optString("e2eeKeyHex", "").ifBlank { null },
            )
        }.getOrNull()
    }

    @Synchronized
    private fun getOrCreateAesKey(): SecretKey {
        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        (ks.getKey(CREDENTIALS_KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            CREDENTIALS_KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGen.init(spec)
        return keyGen.generateKey()
    }

    private fun encryptString(plaintext: String): String? = runCatching {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateAesKey())
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
        val ivB64 = Base64.encodeToString(iv, Base64.NO_WRAP)
        val ctB64 = Base64.encodeToString(ciphertext, Base64.NO_WRAP)
        "$ivB64:$ctB64"
    }.getOrNull()

    private fun decryptStoredCredentials(): String? {
        val encoded = prefs.getString(KEY_CREDENTIALS_ENC, null) ?: return null
        val parts = encoded.split(':')
        if (parts.size != 2) return null
        return runCatching {
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val ct = Base64.decode(parts[1], Base64.NO_WRAP)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateAesKey(), GCMParameterSpec(128, iv))
            String(cipher.doFinal(ct), Charsets.UTF_8)
        }.getOrNull()
    }

    private fun loadRecentUploads(): List<RecentSenderUpload> {
        val raw = prefs.getString("recent_uploads_json", null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    add(
                        RecentSenderUpload(
                            filename = o.optString("filename", "archivo"),
                            byteCount = o.optLong("byteCount", 0L),
                            uploadedAtMs = o.optLong("uploadedAtMs", 0L),
                        )
                    )
                }
            }
        }.getOrDefault(emptyList())
    }

    private fun saveRecentUploads(list: List<RecentSenderUpload>) {
        val arr = JSONArray()
        for (entry in list) {
            arr.put(
                JSONObject()
                    .put("filename", entry.filename)
                    .put("byteCount", entry.byteCount)
                    .put("uploadedAtMs", entry.uploadedAtMs)
            )
        }
        prefs.edit().putString("recent_uploads_json", arr.toString()).apply()
    }

    private class SenderDbHelper(context: Context) : SQLiteOpenHelper(context, DB_NAME, null, DB_VERSION) {
        override fun onConfigure(db: SQLiteDatabase) {
            super.onConfigure(db)
            db.enableWriteAheadLogging()
        }

        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE completed_media (
                    media_key TEXT PRIMARY KEY,
                    transfer_id TEXT NOT NULL,
                    completed_at_ms INTEGER NOT NULL
                )
                """.trimIndent(),
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
    }
}
