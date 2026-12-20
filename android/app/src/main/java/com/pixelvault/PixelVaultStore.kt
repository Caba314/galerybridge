package com.pixelvault

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.os.SystemClock
import android.os.UserManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.text.Normalizer
import java.util.Locale
import java.util.UUID
import java.util.concurrent.CopyOnWriteArraySet
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey

/**
 * Persistent SQLite + AndroidKeyStore-backed store for pairing, resumable transfers,
 * device-scoped folders, multi-instance aliases, and live UI/notification state.
 */
class PixelVaultStore private constructor(private val appContext: Context) {

    companion object {
        const val DEFAULT_CHUNK_BYTES = 8 * 1024 * 1024 // 8 MiB: single-shot for most HEIC/JPEG photos, 2x fewer RTTs for 4K videos
        const val MAX_CHUNK_BYTES = 32 * 1024 * 1024 // 32 MiB max for background upload batches
        const val DEFAULT_PREFERRED_PORT = BuildConfig.DEFAULT_PORT
        const val BASE_MEDIA_FOLDER = BuildConfig.VAULT_BASE_FOLDER
        const val DEFAULT_RETENTION_DAYS = 2L
        const val RETENTION_DAYS = DEFAULT_RETENTION_DAYS
        const val RETENTION_MS = DEFAULT_RETENTION_DAYS * 24L * 60L * 60L * 1000L
        const val STALE_INCOMPLETE_RETENTION_MS = 72L * 60L * 60L * 1000L
        private const val PAIRING_TTL_MS = 120_000L
        private const val MAX_PAIRING_ATTEMPTS = 5
        private const val PREFS_NAME = "pixelvault_prefs"
        private const val KEY_PIXEL_ID = "pixel_id"
        private const val KEY_INSTANCE_ALIAS = "instance_alias"
        private const val KEY_PREFERRED_PORT = "preferred_port"
        private const val KEY_LAST_CLEANUP_AT_MS = "last_cleanup_at_ms"
        private const val KEY_LAST_CLEANUP_DELETED = "last_cleanup_deleted"
        private const val KEY_RETENTION_DAYS = "retention_days"
        private const val KEY_RELAY_URL = "relay_url"
        private const val KEY_RELAY_TOKEN = "relay_token"
        const val DEFAULT_RELAY_URL = "https://159-54-142-160.sslip.io"
        const val DEFAULT_RELAY_TOKEN = ""
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val HMAC_KEY_ALIAS = "pixelvault_token_hmac"

        @Volatile
        private var instance: PixelVaultStore? = null

        fun getInstance(context: Context): PixelVaultStore {
            return instance ?: synchronized(this) {
                instance ?: PixelVaultStore(context.applicationContext).also { instance = it }
            }
        }
    }

    enum class TransferState(val wireValue: String) {
        RECEIVING("receiving"),
        HASH_VERIFIED("hash_verified"),
        VISIBLE_IN_MEDIA_STORE("visible_in_media_store"),
        AWAITING_GOOGLE_PHOTOS("awaiting_google_photos"),
        PURGED_FROM_PIXEL("purged_from_pixel"),
    }

    data class TransferRecord(
        val transferId: String,
        val deviceId: String,
        val assetId: String,
        val filename: String,
        val mimeType: String,
        val byteCount: Long,
        val createdAt: String,
        val expectedSha256: String,
        val actualSha256: String?,
        val chunkBytes: Int,
        val totalChunks: Int,
        val state: TransferState,
        val targetFolder: String,
        val mediaStoreUri: String?,
        val updatedAtMs: Long,
    )

    data class BeginTransferResult(
        val record: TransferRecord,
        val alreadyReceived: Boolean,
        val receivedChunks: List<Int>,
    )

    data class PairingResult(
        val deviceId: String,
        val accessToken: String,
        val pixelId: String,
        val folderName: String,
        val e2eeKeyHex: String,
    )

    data class AuthenticatedDevice(
        val deviceId: String,
        val e2eeKeyHex: String?,
    )

    data class PairedDeviceSummary(
        val deviceId: String,
        val deviceName: String,
        val folderName: String,
        val pairedAtMs: Long,
    )

    data class RecentTransferSummary(
        val filename: String,
        val byteCount: Long,
        val state: TransferState,
        val targetFolder: String,
        val updatedAtMs: Long,
    )

    data class RetentionCleanupResult(
        val checkedCount: Int,
        val deletedMediaCount: Int,
        val clearedAbsentCount: Int,
        val staleIncompleteCount: Int,
        val failedCount: Int,
    )

    data class Snapshot(
        val pixelId: String,
        val instanceAlias: String,
        val preferredPort: Int,
        val serverRunning: Boolean,
        val port: Int?,
        val tlsFingerprintColon: String?,
        val pairingCode: String?,
        val pairingSecondsRemaining: Int,
        val pairedDevices: List<PairedDeviceSummary>,
        val completedCount: Int,
        val storedOnPixelCount: Int,
        val purgedCount: Int,
        val receivingCount: Int,
        val totalBytesReceived: Long,
        val lastCleanupAtMs: Long,
        val lastCleanupDeletedCount: Int,
        val recentTransfers: List<RecentTransferSummary>,
        val lastError: String?,
        val relayUrl: String = "",
        val relayToken: String = "",
        val retentionDays: Int = DEFAULT_RETENTION_DAYS.toInt(),
    )

    sealed class ChunkSaveResult {
        data class Accepted(val bytesWritten: Long, val newlyWritten: Boolean) : ChunkSaveResult()
        data class Error(val httpCode: Int, val message: String) : ChunkSaveResult()
    }

    class InsufficientStorageException(message: String) : IOException(message)

    private val secureRandom = SecureRandom()
    private val dbHelper = DbHelper(appContext)
    private val pendingRoot = File(appContext.filesDir, "pending").apply { mkdirs() }
    private val listeners = CopyOnWriteArraySet<(Snapshot) -> Unit>()
    private val chunkBufferLocal = ThreadLocal.withInitial { ByteArray(128 * 1024) }

    private val lock = Any()
    private val transferLock = Any()
    private val cleanupLock = Any()
    private var serverRunning = false
    private var boundPort: Int? = null
    private var tlsFingerprintColon: String? = null
    private var activePairingCode: String? = null
    private var pairingExpiresElapsedMs: Long = 0L
    private var pairingFailedAttempts: Int = 0
    private var lastError: String? = null

    val pixelId: String by lazy {
        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.getString(KEY_PIXEL_ID, null) ?: run {
            val generated = "pixel-" + UUID.randomUUID().toString().take(8)
            prefs.edit().putString(KEY_PIXEL_ID, generated).apply()
            generated
        }
    }

    fun getInstanceAlias(): String {
        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val saved = prefs.getString(KEY_INSTANCE_ALIAS, null)?.trim()
        if (!saved.isNullOrEmpty()) return saved
        if (BuildConfig.DEFAULT_PORT != 8443) {
            return appContext.applicationInfo.loadLabel(appContext.packageManager)?.toString()?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: "GaleryBridge"
        }
        val isPrimaryProfile = runCatching {
            (appContext.getSystemService(Context.USER_SERVICE) as? UserManager)?.isSystemUser ?: true
        }.getOrDefault(true)
        return if (isPrimaryProfile) "Principal" else "Perfil 2"
    }

    fun getPreferredPort(): Int {
        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val fallback = if (BuildConfig.DEFAULT_PORT == 8443 && !getInstanceAlias().equals("Principal", ignoreCase = true)) {
            DEFAULT_PREFERRED_PORT + 1
        } else {
            DEFAULT_PREFERRED_PORT
        }
        val saved = prefs.getInt(KEY_PREFERRED_PORT, fallback)
        return if (saved in 1024..65535) saved else DEFAULT_PREFERRED_PORT
    }

    fun updateInstanceConfig(aliasRaw: String, preferredPortRaw: Int?) {
        val alias = sanitizeDisplayText(aliasRaw, fallback = getInstanceAlias(), maxLen = 32)
        val port = preferredPortRaw?.takeIf { it in 1024..65535 } ?: getPreferredPort()
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_INSTANCE_ALIAS, alias)
            .putInt(KEY_PREFERRED_PORT, port)
            .apply()
        notifyListeners()
    }

    fun getRelayUrl(): String {
        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.contains(KEY_RELAY_URL)) return DEFAULT_RELAY_URL
        return prefs.getString(KEY_RELAY_URL, "")
            .orEmpty()
            .trim()
            .trimEnd('/')
    }

    fun getRelayToken(): String {
        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.contains(KEY_RELAY_TOKEN)) return DEFAULT_RELAY_TOKEN
        return prefs.getString(KEY_RELAY_TOKEN, "")
            .orEmpty()
            .trim()
    }

    fun updateRelayConfig(urlRaw: String, tokenRaw: String) {
        val cleanUrl = urlRaw.trim().trimEnd('/')
        val cleanToken = tokenRaw.trim()
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_RELAY_URL, cleanUrl)
            .putString(KEY_RELAY_TOKEN, cleanToken)
            .apply()
        notifyListeners()
    }

    fun getRetentionDays(): Int {
        val saved = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getInt(KEY_RETENTION_DAYS, DEFAULT_RETENTION_DAYS.toInt())
        return saved.coerceIn(1, 90)
    }

    fun setRetentionDays(days: Int) {
        val clamped = days.coerceIn(1, 90)
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putInt(KEY_RETENTION_DAYS, clamped)
            .apply()
        notifyListeners()
    }

    fun addListener(listener: (Snapshot) -> Unit) {
        listeners.add(listener)
        listener(getSnapshot())
    }

    fun removeListener(listener: (Snapshot) -> Unit) {
        listeners.remove(listener)
    }

    fun updateServerState(
        running: Boolean,
        port: Int?,
        fingerprintColon: String?,
        error: String? = null,
        preserveError: Boolean = false,
    ) {
        synchronized(lock) {
            serverRunning = running
            boundPort = port
            if (fingerprintColon != null) {
                tlsFingerprintColon = fingerprintColon
            }
            if (!preserveError) {
                lastError = error
            }
        }
        notifyListeners()
    }

    fun setLastError(error: String?) {
        synchronized(lock) {
            lastError = error
        }
        notifyListeners()
    }

    fun generatePairingCode(): String {
        val code = String.format(Locale.US, "%06d", secureRandom.nextInt(1_000_000))
        synchronized(lock) {
            activePairingCode = code
            pairingExpiresElapsedMs = SystemClock.elapsedRealtime() + PAIRING_TTL_MS
            pairingFailedAttempts = 0
        }
        notifyListeners()
        return code
    }

    fun clearExpiredPairingIfNeeded() {
        val changed = synchronized(lock) {
            if (activePairingCode != null && SystemClock.elapsedRealtime() >= pairingExpiresElapsedMs) {
                activePairingCode = null
                pairingExpiresElapsedMs = 0L
                pairingFailedAttempts = 0
                true
            } else {
                false
            }
        }
        if (changed) notifyListeners()
    }

    fun pairDevice(submittedCode: String, deviceNameRaw: String): PairingResult? {
        val cleanName = sanitizeDisplayText(deviceNameRaw, fallback = "iPhone", maxLen = 64)
        val matched = synchronized(lock) {
            val currentCode = activePairingCode ?: return@synchronized false
            if (SystemClock.elapsedRealtime() >= pairingExpiresElapsedMs) {
                activePairingCode = null
                pairingExpiresElapsedMs = 0L
                pairingFailedAttempts = 0
                return@synchronized false
            }

            val a = currentCode.toByteArray(Charsets.UTF_8)
            val b = submittedCode.trim().toByteArray(Charsets.UTF_8)
            if (MessageDigest.isEqual(a, b)) {
                // Single-use: consume immediately.
                activePairingCode = null
                pairingExpiresElapsedMs = 0L
                pairingFailedAttempts = 0
                true
            } else {
                pairingFailedAttempts++
                if (pairingFailedAttempts >= MAX_PAIRING_ATTEMPTS) {
                    activePairingCode = null
                    pairingExpiresElapsedMs = 0L
                    pairingFailedAttempts = 0
                }
                false
            }
        }

        if (!matched) {
            notifyListeners()
            return null
        }

        val deviceId = UUID.randomUUID().toString()
        val tokenBytes = ByteArray(32).also { secureRandom.nextBytes(it) }
        val accessToken = Base64.encodeToString(
            tokenBytes,
            Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING,
        )
        val tokenDigest = computeTokenDigest(accessToken)
        val e2eeKeyHex = E2eeCrypto.generateKeyHex()
        val e2eeKeyWrapped = E2eeCrypto.wrapKeyForStorage(e2eeKeyHex)
        val now = System.currentTimeMillis()

        val db = dbHelper.writableDatabase
        val folderName = allocateUniqueFolderName(db, cleanName, deviceId)
        db.insertOrThrow(
            "paired_devices",
            null,
            ContentValues().apply {
                put("device_id", deviceId)
                put("device_name", cleanName)
                put("folder_name", folderName)
                put("token_digest", tokenDigest)
                put("paired_at_ms", now)
                put("revoked", 0)
                put("e2ee_key_enc", e2eeKeyWrapped)
            },
        )
        notifyListeners()
        return PairingResult(
            deviceId = deviceId,
            accessToken = accessToken,
            pixelId = pixelId,
            folderName = folderName,
            e2eeKeyHex = e2eeKeyHex,
        )
    }

    fun authenticateDevice(authHeader: String?): AuthenticatedDevice? {
        if (authHeader.isNullOrBlank()) return null
        val prefix = "Bearer "
        if (!authHeader.startsWith(prefix, ignoreCase = true)) return null
        val rawToken = authHeader.substring(prefix.length).trim()
        if (rawToken.isEmpty()) return null

        val candidateDigest = computeTokenDigest(rawToken)
        val db = dbHelper.readableDatabase
        db.rawQuery(
            "SELECT device_id, token_digest, e2ee_key_enc FROM paired_devices WHERE revoked = 0",
            null,
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val deviceId = cursor.getString(0)
                val storedDigest = cursor.getBlob(1)
                if (MessageDigest.isEqual(candidateDigest, storedDigest)) {
                    val wrappedKey = cursor.getString(2)
                    val e2eeKey = E2eeCrypto.unwrapKeyFromStorage(wrappedKey)
                    return AuthenticatedDevice(deviceId = deviceId, e2eeKeyHex = e2eeKey)
                }
            }
        }
        return null
    }

    fun validateBearerToken(authHeader: String?): String? {
        return authenticateDevice(authHeader)?.deviceId
    }

    fun revokeAllDevices(): Int {
        val count = dbHelper.writableDatabase.update(
            "paired_devices",
            ContentValues().apply { put("revoked", 1) },
            "revoked = 0",
            null,
        )
        notifyListeners()
        return count
    }

    fun revokeDevice(deviceId: String): Boolean {
        val count = dbHelper.writableDatabase.update(
            "paired_devices",
            ContentValues().apply { put("revoked", 1) },
            "device_id = ? AND revoked = 0",
            arrayOf(deviceId),
        )
        if (count > 0) {
            notifyListeners()
        }
        return count > 0
    }

    fun beginTransfer(
        deviceIdRaw: String,
        assetIdRaw: String,
        filenameRaw: String,
        mimeTypeRaw: String,
        byteCount: Long,
        createdAtRaw: String,
        sha256Raw: String,
        preferredChunkBytes: Int? = null,
        availableStorageBytes: Long? = null,
    ): BeginTransferResult {
        val deviceId = deviceIdRaw.trim()
        val assetId = assetIdRaw.trim()
        val filename = sanitizeFilename(filenameRaw)
        val mimeType = sanitizeMimeType(mimeTypeRaw, filename)
        val sha256 = sha256Raw.trim().lowercase(Locale.US)
        val createdAt = createdAtRaw.trim().ifEmpty { "" }

        require(assetId.isNotEmpty() && assetId.length <= 256) { "Invalid assetId" }
        require(byteCount >= 0L) { "Invalid byteCount" }
        require(isValidSha256Hex(sha256)) { "Invalid sha256" }

        var insertedNew = false
        val result = synchronized(transferLock) {
            val existing = findTransferByAssetAndHash(deviceId, assetId, sha256)
            if (existing != null) {
                if (existing.state != TransferState.RECEIVING) {
                    return@synchronized BeginTransferResult(
                        record = existing,
                        alreadyReceived = true,
                        receivedChunks = emptyList(),
                    )
                }
                val validChunks = verifyExistingChunks(existing)
                return@synchronized BeginTransferResult(
                    record = existing,
                    alreadyReceived = false,
                    receivedChunks = validChunks,
                )
            }

            if (availableStorageBytes != null && availableStorageBytes >= 0L && availableStorageBytes < byteCount) {
                throw InsufficientStorageException("Insufficient storage on Pixel")
            }

            val folderName = resolveDeviceFolderName(deviceId)
            val targetFolder = "$BASE_MEDIA_FOLDER/$folderName"
            val transferId = UUID.randomUUID().toString()
            val chosenChunkBytes = (preferredChunkBytes ?: DEFAULT_CHUNK_BYTES)
                .coerceIn(DEFAULT_CHUNK_BYTES, MAX_CHUNK_BYTES)
            val totalChunks = if (byteCount == 0L) {
                0
            } else {
                ((byteCount + chosenChunkBytes.toLong() - 1L) / chosenChunkBytes.toLong()).toInt()
            }
            val now = System.currentTimeMillis()

            val record = TransferRecord(
                transferId = transferId,
                deviceId = deviceId,
                assetId = assetId,
                filename = filename,
                mimeType = mimeType,
                byteCount = byteCount,
                createdAt = createdAt,
                expectedSha256 = sha256,
                actualSha256 = null,
                chunkBytes = chosenChunkBytes,
                totalChunks = totalChunks,
                state = TransferState.RECEIVING,
                targetFolder = targetFolder,
                mediaStoreUri = null,
                updatedAtMs = now,
            )

            val db = dbHelper.writableDatabase
            db.insertOrThrow(
                "transfers",
                null,
                ContentValues().apply {
                    put("transfer_id", record.transferId)
                    put("device_id", record.deviceId)
                    put("asset_id", record.assetId)
                    put("filename", record.filename)
                    put("mime_type", record.mimeType)
                    put("byte_count", record.byteCount)
                    put("created_at", record.createdAt)
                    put("expected_sha256", record.expectedSha256)
                    putNull("actual_sha256")
                    put("chunk_bytes", record.chunkBytes)
                    put("total_chunks", record.totalChunks)
                    put("state", record.state.wireValue)
                    put("target_folder", record.targetFolder)
                    putNull("media_store_uri")
                    put("updated_at_ms", record.updatedAtMs)
                },
            )
            transferStagingDir(transferId).mkdirs()
            insertedNew = true

            BeginTransferResult(
                record = record,
                alreadyReceived = false,
                receivedChunks = emptyList(),
            )
        }
        if (insertedNew) {
            notifyListeners()
        }
        return result
    }

    fun saveChunk(
        transferId: String,
        chunkIndex: Int,
        bodyStream: InputStream,
        declaredContentLength: Long?,
    ): ChunkSaveResult {
        val record = getTransfer(transferId)
            ?: return ChunkSaveResult.Error(404, "Transfer not found")
        if (record.state != TransferState.RECEIVING) {
            return ChunkSaveResult.Error(409, "Transfer already finalized")
        }
        if (chunkIndex < 0 || chunkIndex >= record.totalChunks) {
            return ChunkSaveResult.Error(400, "Chunk index out of range")
        }

        val expectedSize = expectedChunkSize(record, chunkIndex)
        if (declaredContentLength != null && declaredContentLength != expectedSize) {
            return ChunkSaveResult.Error(
                400,
                "Unexpected Content-Length $declaredContentLength; expected $expectedSize",
            )
        }

        val stagingDir = transferStagingDir(transferId).apply { mkdirs() }
        val uniqueSuffix = UUID.randomUUID().toString().take(8)
        val tempFile = File(stagingDir, "chunk_${chunkIndex}_${uniqueSuffix}.part.tmp")
        val finalFile = File(stagingDir, "chunk_$chunkIndex.part")

        var totalWritten = 0L
        val buffer = chunkBufferLocal.get() ?: ByteArray(128 * 1024)
        try {
            FileOutputStream(tempFile).use { out ->
                while (true) {
                    val read = bodyStream.read(buffer)
                    if (read == -1) break
                    totalWritten += read
                    if (totalWritten > expectedSize) {
                        throw IllegalArgumentException("Chunk exceeds expected byte size")
                    }
                    out.write(buffer, 0, read)
                }
                out.flush()
            }
        } catch (e: IllegalArgumentException) {
            tempFile.delete()
            return ChunkSaveResult.Error(400, e.message ?: "Chunk too large")
        } catch (t: Throwable) {
            tempFile.delete()
            throw t
        }

        if (totalWritten != expectedSize) {
            tempFile.delete()
            return ChunkSaveResult.Error(
                400,
                "Incomplete chunk: received $totalWritten of $expectedSize bytes",
            )
        }

        val alreadyPresent = finalFile.isFile && finalFile.length() == expectedSize
        var renamed = tempFile.renameTo(finalFile)
        if (!renamed && finalFile.exists()) {
            finalFile.delete()
            renamed = tempFile.renameTo(finalFile)
        }
        if (!renamed) {
            tempFile.delete()
            throw IOException("Unable to commit chunk file")
        }

        val now = System.currentTimeMillis()
        val db = dbHelper.writableDatabase
        db.insertWithOnConflict(
            "transfer_chunks",
            null,
            ContentValues().apply {
                put("transfer_id", transferId)
                put("chunk_index", chunkIndex)
                put("byte_count", totalWritten)
                put("received_at_ms", now)
            },
            SQLiteDatabase.CONFLICT_REPLACE,
        )
        if (chunkIndex == 0 || chunkIndex % 8 == 0) {
            db.update(
                "transfers",
                ContentValues().apply { put("updated_at_ms", now) },
                "transfer_id = ?",
                arrayOf(transferId),
            )
        }
        return ChunkSaveResult.Accepted(bytesWritten = totalWritten, newlyWritten = !alreadyPresent)
    }

    fun computeRemainingBytes(begin: BeginTransferResult): Long {
        if (begin.alreadyReceived) return 0L
        if (begin.receivedChunks.isEmpty()) return begin.record.byteCount
        var receivedBytes = 0L
        for (idx in begin.receivedChunks) {
            if (idx in 0 until begin.record.totalChunks) {
                receivedBytes += expectedChunkSize(begin.record, idx)
            }
        }
        return (begin.record.byteCount - receivedBytes).coerceAtLeast(0L)
    }

    fun getTransfer(transferId: String): TransferRecord? {
        if (!isSafeId(transferId)) return null
        val db = dbHelper.readableDatabase
        db.rawQuery(
            """
            SELECT transfer_id, device_id, asset_id, filename, mime_type, byte_count, created_at,
                   expected_sha256, actual_sha256, chunk_bytes, total_chunks, state,
                   target_folder, media_store_uri, updated_at_ms
            FROM transfers
            WHERE transfer_id = ?
            """.trimIndent(),
            arrayOf(transferId),
        ).use { cursor ->
            return if (cursor.moveToFirst()) readTransferCursor(cursor) else null
        }
    }

    fun collectOrderedChunksForCompletion(record: TransferRecord): List<File>? {
        val dir = transferStagingDir(record.transferId)
        val files = ArrayList<File>(record.totalChunks)
        for (i in 0 until record.totalChunks) {
            val file = File(dir, "chunk_$i.part")
            if (!file.isFile || file.length() != expectedChunkSize(record, i)) {
                return null
            }
            files.add(file)
        }
        return files
    }

    fun updateTransferState(
        transferId: String,
        state: TransferState,
        actualSha256: String? = null,
        mediaStoreUri: String? = null,
        actualTargetFolder: String? = null,
    ) {
        val now = System.currentTimeMillis()
        val values = ContentValues().apply {
            put("state", state.wireValue)
            put("updated_at_ms", now)
            if (actualSha256 != null) put("actual_sha256", actualSha256)
            if (mediaStoreUri != null) put("media_store_uri", mediaStoreUri)
            if (!actualTargetFolder.isNullOrBlank()) put("target_folder", actualTargetFolder)
        }
        dbHelper.writableDatabase.update(
            "transfers",
            values,
            "transfer_id = ?",
            arrayOf(transferId),
        )
        notifyListeners()
    }

    fun cleanupStaging(transferId: String) {
        if (!isSafeId(transferId)) return
        transferStagingDir(transferId).deleteRecursively()
        runCatching {
            dbHelper.writableDatabase.delete("transfer_chunks", "transfer_id = ?", arrayOf(transferId))
        }
    }

    /**
     * Deletes local receptor copies from Pictures/GaleryBridge (or fallback folders) whose Pixel commit age
     * exceeds [retentionMs] (measured from updated_at_ms when received, NOT EXIF creation date),
     * preserving DB records with state PURGED_FROM_PIXEL for dedup so the iPhone does not re-upload.
     */
    fun countLocalCopies(context: Context): Int {
        return MediaVaultWriter.countLocalVaultMedia(context)
    }

    fun runRetentionCleanup(
        context: Context,
        retentionMs: Long = getRetentionDays().toLong() * 24L * 60L * 60L * 1000L,
    ): RetentionCleanupResult {
        return synchronized(cleanupLock) {
            val now = System.currentTimeMillis()
            val forceAll = retentionMs <= 0L
            val cutoffMs = if (forceAll) Long.MAX_VALUE else now - retentionMs
            val candidates = findExpiredCommittedTransfers(cutoffMs)

            var deletedMediaCount = 0
            var clearedAbsentCount = 0
            var failedCount = 0

            for (record in candidates) {
                when (MediaVaultWriter.deleteCommittedMedia(context, record.mediaStoreUri)) {
                    MediaVaultWriter.DeleteMediaOutcome.DELETED -> {
                        markPurgedFromPixel(record.transferId, now)
                        deletedMediaCount++
                    }
                    MediaVaultWriter.DeleteMediaOutcome.ALREADY_ABSENT -> {
                        markPurgedFromPixel(record.transferId, now)
                        clearedAbsentCount++
                    }
                    MediaVaultWriter.DeleteMediaOutcome.FAILED -> {
                        failedCount++
                    }
                }
            }

            // Also sweep any orphaned/legacy files in Pictures|Movies/(GaleryBridge|PixelVault)
            // older than cutoffMs (e.g., from before package migration or DB reset).
            val sweep = MediaVaultWriter.purgeLocalVaultMedia(context, cutoffMs)
            deletedMediaCount += sweep.deletedCount
            failedCount += sweep.failedCount

            val staleCutoffMs = if (forceAll) {
                now - STALE_INCOMPLETE_RETENTION_MS
            } else {
                now - minOf(retentionMs, STALE_INCOMPLETE_RETENTION_MS)
            }
            val staleIncompleteCount = cleanupStaleIncompleteTransfers(staleCutoffMs)
            appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putLong(KEY_LAST_CLEANUP_AT_MS, now)
                .putInt(KEY_LAST_CLEANUP_DELETED, deletedMediaCount)
                .apply()

            notifyListeners()
            RetentionCleanupResult(
                checkedCount = candidates.size + sweep.deletedCount + sweep.failedCount,
                deletedMediaCount = deletedMediaCount,
                clearedAbsentCount = clearedAbsentCount,
                staleIncompleteCount = staleIncompleteCount,
                failedCount = failedCount,
            )
        }
    }

    private fun findExpiredCommittedTransfers(cutoffMs: Long): List<TransferRecord> {
        val db = dbHelper.readableDatabase
        val records = mutableListOf<TransferRecord>()
        db.rawQuery(
            """
            SELECT transfer_id, device_id, asset_id, filename, mime_type, byte_count, created_at,
                   expected_sha256, actual_sha256, chunk_bytes, total_chunks, state,
                   target_folder, media_store_uri, updated_at_ms
            FROM transfers
            WHERE state IN ('hash_verified', 'visible_in_media_store', 'awaiting_google_photos')
              AND updated_at_ms <= ?
            ORDER BY updated_at_ms ASC
            """.trimIndent(),
            arrayOf(cutoffMs.toString()),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                records.add(readTransferCursor(cursor))
            }
        }
        return records
    }

    private fun markPurgedFromPixel(transferId: String, nowMs: Long) {
        val values = ContentValues().apply {
            put("state", TransferState.PURGED_FROM_PIXEL.wireValue)
            putNull("media_store_uri")
            put("updated_at_ms", nowMs)
        }
        dbHelper.writableDatabase.update(
            "transfers",
            values,
            "transfer_id = ?",
            arrayOf(transferId),
        )
    }

    private fun cleanupStaleIncompleteTransfers(cutoffMs: Long): Int {
        val db = dbHelper.writableDatabase
        val staleIds = mutableListOf<String>()
        db.rawQuery(
            "SELECT transfer_id FROM transfers WHERE state = 'receiving' AND updated_at_ms <= ?",
            arrayOf(cutoffMs.toString()),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                staleIds.add(cursor.getString(0))
            }
        }
        for (transferId in staleIds) {
            cleanupStaging(transferId)
            db.delete("transfers", "transfer_id = ?", arrayOf(transferId))
        }
        val activeReceivingIds = mutableSetOf<String>()
        db.rawQuery("SELECT transfer_id FROM transfers WHERE state = 'receiving'", null).use { c ->
            while (c.moveToNext()) {
                activeReceivingIds.add(c.getString(0))
            }
        }
        val orphanGraceCutoff = System.currentTimeMillis() - 5L * 60L * 1000L
        var orphanDirsRemoved = 0
        pendingRoot.listFiles()?.forEach { entry ->
            if (entry.isDirectory && entry.name !in activeReceivingIds && entry.lastModified() <= orphanGraceCutoff) {
                if (entry.deleteRecursively()) {
                    orphanDirsRemoved++
                }
            }
        }
        return staleIds.size + orphanDirsRemoved
    }

    fun getSnapshot(): Snapshot {
        val db = dbHelper.readableDatabase
        val paired = mutableListOf<PairedDeviceSummary>()
        db.rawQuery(
            "SELECT device_id, device_name, folder_name, paired_at_ms FROM paired_devices WHERE revoked = 0 ORDER BY paired_at_ms DESC",
            null,
        ).use { c ->
            while (c.moveToNext()) {
                val deviceId = c.getString(0)
                val deviceName = c.getString(1)
                val storedFolder = c.getString(2).orEmpty().trim()
                val folderName = storedFolder.ifEmpty { sanitizeFolderSegment(deviceName) }
                paired.add(
                    PairedDeviceSummary(
                        deviceId = deviceId,
                        deviceName = deviceName,
                        folderName = folderName,
                        pairedAtMs = c.getLong(3),
                    ),
                )
            }
        }

        var completedCount = 0
        var storedOnPixelCount = 0
        var purgedCount = 0
        var receivingCount = 0
        var totalBytesReceived = 0L
        db.rawQuery(
            """
            SELECT
                COALESCE(SUM(CASE WHEN state != 'receiving' THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state IN ('hash_verified', 'visible_in_media_store', 'awaiting_google_photos') THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 'purged_from_pixel' THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state = 'receiving' THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN state != 'receiving' THEN byte_count ELSE 0 END), 0)
            FROM transfers
            """.trimIndent(),
            null,
        ).use { c ->
            if (c.moveToFirst()) {
                completedCount = c.getInt(0)
                storedOnPixelCount = c.getInt(1)
                purgedCount = c.getInt(2)
                receivingCount = c.getInt(3)
                totalBytesReceived = c.getLong(4)
            }
        }

        val recent = mutableListOf<RecentTransferSummary>()
        db.rawQuery(
            "SELECT filename, byte_count, state, target_folder, updated_at_ms FROM transfers ORDER BY updated_at_ms DESC LIMIT 5",
            null,
        ).use { c ->
            while (c.moveToNext()) {
                val state = TransferState.entries.firstOrNull { it.wireValue == c.getString(2) }
                    ?: TransferState.RECEIVING
                val folder = c.getString(3).orEmpty().ifBlank { BASE_MEDIA_FOLDER }
                recent.add(
                    RecentTransferSummary(
                        filename = c.getString(0),
                        byteCount = c.getLong(1),
                        state = state,
                        targetFolder = folder,
                        updatedAtMs = c.getLong(4),
                    ),
                )
            }
        }

        val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val lastCleanupAtMs = prefs.getLong(KEY_LAST_CLEANUP_AT_MS, 0L)
        val lastCleanupDeleted = prefs.getInt(KEY_LAST_CLEANUP_DELETED, 0)
        val alias = getInstanceAlias()
        val prefPort = getPreferredPort()
        val relayUrl = getRelayUrl()
        val relayToken = getRelayToken()
        val retentionDays = getRetentionDays()

        return synchronized(lock) {
            val remainingMs = pairingExpiresElapsedMs - SystemClock.elapsedRealtime()
            val code = if (activePairingCode != null && remainingMs > 0L) activePairingCode else null
            val remainingSec = if (code != null) ((remainingMs + 999L) / 1000L).toInt() else 0
            Snapshot(
                pixelId = pixelId,
                instanceAlias = alias,
                preferredPort = prefPort,
                serverRunning = serverRunning,
                port = boundPort,
                tlsFingerprintColon = tlsFingerprintColon,
                pairingCode = code,
                pairingSecondsRemaining = remainingSec,
                pairedDevices = paired,
                completedCount = completedCount,
                storedOnPixelCount = storedOnPixelCount,
                purgedCount = purgedCount,
                receivingCount = receivingCount,
                totalBytesReceived = totalBytesReceived,
                lastCleanupAtMs = lastCleanupAtMs,
                lastCleanupDeletedCount = lastCleanupDeleted,
                recentTransfers = recent,
                lastError = lastError,
                relayUrl = relayUrl,
                relayToken = relayToken,
                retentionDays = retentionDays,
            )
        }
    }

    private fun notifyListeners() {
        val snap = getSnapshot()
        for (listener in listeners) {
            listener(snap)
        }
    }

    private fun findTransferByAssetAndHash(deviceId: String, assetId: String, sha256: String): TransferRecord? {
        val db = dbHelper.readableDatabase
        db.rawQuery(
            """
            SELECT transfer_id, device_id, asset_id, filename, mime_type, byte_count, created_at,
                   expected_sha256, actual_sha256, chunk_bytes, total_chunks, state,
                   target_folder, media_store_uri, updated_at_ms
            FROM transfers
            WHERE device_id = ? AND asset_id = ? AND expected_sha256 = ?
            ORDER BY updated_at_ms DESC
            LIMIT 1
            """.trimIndent(),
            arrayOf(deviceId, assetId, sha256),
        ).use { cursor ->
            if (cursor.moveToFirst()) return readTransferCursor(cursor)
        }

        if (deviceId.isNotEmpty()) {
            db.rawQuery(
                """
                SELECT transfer_id, device_id, asset_id, filename, mime_type, byte_count, created_at,
                       expected_sha256, actual_sha256, chunk_bytes, total_chunks, state,
                       target_folder, media_store_uri, updated_at_ms
                FROM transfers
                WHERE device_id = '' AND asset_id = ? AND expected_sha256 = ?
                ORDER BY updated_at_ms DESC
                LIMIT 1
                """.trimIndent(),
                arrayOf(assetId, sha256),
            ).use { cursor ->
                if (cursor.moveToFirst()) return readTransferCursor(cursor)
            }
        }
        return null
    }

    private fun resolveDeviceFolderName(deviceId: String): String {
        if (deviceId.isBlank()) return "Shared"
        val db = dbHelper.writableDatabase
        db.rawQuery(
            "SELECT device_name, folder_name FROM paired_devices WHERE device_id = ? LIMIT 1",
            arrayOf(deviceId),
        ).use { cursor ->
            if (cursor.moveToFirst()) {
                val deviceName = cursor.getString(0).orEmpty()
                val folderName = cursor.getString(1).orEmpty().trim()
                if (folderName.isNotEmpty()) {
                    return sanitizeFolderSegment(folderName)
                }
                val allocated = allocateUniqueFolderName(db, deviceName, deviceId)
                db.update(
                    "paired_devices",
                    ContentValues().apply { put("folder_name", allocated) },
                    "device_id = ?",
                    arrayOf(deviceId),
                )
                return allocated
            }
        }
        return "Shared"
    }

    private fun allocateUniqueFolderName(db: SQLiteDatabase, deviceName: String, deviceId: String): String {
        val base = sanitizeFolderSegment(deviceName)
        val used = HashSet<String>()
        db.rawQuery(
            "SELECT device_id, folder_name FROM paired_devices WHERE revoked = 0",
            null,
        ).use { c ->
            while (c.moveToNext()) {
                val existingId = c.getString(0)
                val existingFolder = c.getString(1).orEmpty().trim()
                if (existingId != deviceId && existingFolder.isNotEmpty()) {
                    used.add(existingFolder.lowercase(Locale.US))
                }
            }
        }
        if (!used.contains(base.lowercase(Locale.US))) {
            return base
        }
        val suffix = deviceId.take(4).ifEmpty { "2" }
        var candidate = "${base.take(42)}_$suffix"
        var counter = 2
        while (used.contains(candidate.lowercase(Locale.US))) {
            candidate = "${base.take(38)}_${suffix}_$counter"
            counter++
        }
        return candidate
    }

    private fun verifyExistingChunks(record: TransferRecord): List<Int> {
        val dir = transferStagingDir(record.transferId)
        val present = mutableListOf<Int>()
        for (i in 0 until record.totalChunks) {
            val file = File(dir, "chunk_$i.part")
            if (file.isFile && file.length() == expectedChunkSize(record, i)) {
                present.add(i)
            }
        }
        return present
    }

    private fun expectedChunkSize(record: TransferRecord, index: Int): Long {
        if (record.totalChunks <= 0) return 0L
        return if (index < record.totalChunks - 1) {
            record.chunkBytes.toLong()
        } else {
            record.byteCount - index.toLong() * record.chunkBytes.toLong()
        }
    }

    private fun transferStagingDir(transferId: String): File {
        require(isSafeId(transferId)) { "Invalid transferId" }
        return File(pendingRoot, transferId)
    }

    private fun readTransferCursor(cursor: android.database.Cursor): TransferRecord {
        val stateStr = cursor.getString(11)
        val state = TransferState.entries.firstOrNull { it.wireValue == stateStr }
            ?: TransferState.RECEIVING
        val storedFolder = cursor.getString(12).orEmpty().ifBlank { BASE_MEDIA_FOLDER }
        return TransferRecord(
            transferId = cursor.getString(0),
            deviceId = cursor.getString(1).orEmpty(),
            assetId = cursor.getString(2),
            filename = cursor.getString(3),
            mimeType = cursor.getString(4),
            byteCount = cursor.getLong(5),
            createdAt = cursor.getString(6),
            expectedSha256 = cursor.getString(7),
            actualSha256 = cursor.getString(8),
            chunkBytes = cursor.getInt(9),
            totalChunks = cursor.getInt(10),
            state = state,
            targetFolder = storedFolder,
            mediaStoreUri = cursor.getString(13),
            updatedAtMs = cursor.getLong(14),
        )
    }

    private fun computeTokenDigest(rawToken: String): ByteArray {
        val key = getOrCreateHmacKey()
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(key)
        return mac.doFinal(rawToken.toByteArray(Charsets.UTF_8))
    }

    @Synchronized
    private fun getOrCreateHmacKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        (keyStore.getKey(HMAC_KEY_ALIAS, null) as? SecretKey)?.let { return it }

        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_HMAC_SHA256,
            KEYSTORE_PROVIDER,
        )
        val spec = KeyGenParameterSpec.Builder(
            HMAC_KEY_ALIAS,
            KeyProperties.PURPOSE_SIGN,
        ).build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    private fun sanitizeFilename(raw: String): String {
        val base = raw.replace('\\', '/').substringAfterLast('/').trim()
        val cleaned = base.replace(Regex("[^A-Za-z0-9._-]"), "_").trim('.')
        return cleaned.ifEmpty { "IMG_${System.currentTimeMillis()}.bin" }.take(120)
    }

    private fun sanitizeFolderSegment(raw: String): String {
        val normalized = Normalizer.normalize(raw.trim(), Normalizer.Form.NFD)
            .replace(Regex("\\p{InCombiningDiacriticalMarks}+"), "")
        val cleaned = normalized
            .replace(Regex("[^A-Za-z0-9_-]+"), "_")
            .replace(Regex("_+"), "_")
            .trim('_', '.')
            .take(48)
        return if (cleaned.isEmpty() || cleaned == "." || cleaned == "..") "iPhone" else cleaned
    }

    private fun sanitizeMimeType(raw: String, filename: String): String {
        val normalized = raw.trim().lowercase(Locale.US)
        if (normalized.matches(Regex("[a-z0-9.+-]+/[a-z0-9.+-]+"))) {
            return normalized
        }
        val ext = filename.substringAfterLast('.', "").lowercase(Locale.US)
        return when (ext) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "heic", "heif" -> "image/heic"
            "dng" -> "image/x-adobe-dng"
            "mov" -> "video/quicktime"
            "mp4", "m4v" -> "video/mp4"
            else -> "application/octet-stream"
        }
    }

    private fun sanitizeDisplayText(raw: String, fallback: String, maxLen: Int): String {
        val cleaned = raw.trim().replace(Regex("[\\r\\n\\t\\p{Cntrl}]"), " ").trim()
        return if (cleaned.isEmpty()) fallback else cleaned.take(maxLen)
    }

    private fun isValidSha256Hex(value: String): Boolean {
        return value.length == 64 && value.all { it in '0'..'9' || it in 'a'..'f' }
    }

    private fun isSafeId(id: String): Boolean {
        return id.isNotEmpty() && id.length <= 64 && id.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' }
    }

    private class DbHelper(context: Context) : SQLiteOpenHelper(context, "pixelvault.db", null, 4) {
        override fun onConfigure(db: SQLiteDatabase) {
            super.onConfigure(db)
            db.enableWriteAheadLogging()
        }

        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE paired_devices (
                    device_id TEXT PRIMARY KEY,
                    device_name TEXT NOT NULL,
                    folder_name TEXT NOT NULL DEFAULT '',
                    token_digest BLOB NOT NULL,
                    paired_at_ms INTEGER NOT NULL,
                    revoked INTEGER NOT NULL DEFAULT 0,
                    e2ee_key_enc TEXT NOT NULL DEFAULT ''
                )
                """.trimIndent(),
            )
            db.execSQL(
                """
                CREATE TABLE transfers (
                    transfer_id TEXT PRIMARY KEY,
                    device_id TEXT NOT NULL DEFAULT '',
                    asset_id TEXT NOT NULL,
                    filename TEXT NOT NULL,
                    mime_type TEXT NOT NULL,
                    byte_count INTEGER NOT NULL,
                    created_at TEXT NOT NULL,
                    expected_sha256 TEXT NOT NULL,
                    actual_sha256 TEXT,
                    chunk_bytes INTEGER NOT NULL,
                    total_chunks INTEGER NOT NULL,
                    state TEXT NOT NULL,
                    target_folder TEXT NOT NULL DEFAULT '',
                    media_store_uri TEXT,
                    updated_at_ms INTEGER NOT NULL
                )
                """.trimIndent(),
            )
            db.execSQL(
                "CREATE INDEX idx_transfers_device_asset_hash ON transfers(device_id, asset_id, expected_sha256)",
            )
            db.execSQL(
                "CREATE INDEX idx_transfers_updated_at ON transfers(updated_at_ms DESC)",
            )
            db.execSQL(
                """
                CREATE TABLE transfer_chunks (
                    transfer_id TEXT NOT NULL,
                    chunk_index INTEGER NOT NULL,
                    byte_count INTEGER NOT NULL,
                    received_at_ms INTEGER NOT NULL,
                    PRIMARY KEY (transfer_id, chunk_index)
                )
                """.trimIndent(),
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
            if (oldVersion < 2) {
                runCatching {
                    db.execSQL("ALTER TABLE paired_devices ADD COLUMN folder_name TEXT NOT NULL DEFAULT ''")
                }
                runCatching {
                    db.execSQL("ALTER TABLE transfers ADD COLUMN device_id TEXT NOT NULL DEFAULT ''")
                }
                runCatching {
                    db.execSQL("ALTER TABLE transfers ADD COLUMN target_folder TEXT NOT NULL DEFAULT ''")
                }
                runCatching {
                    db.execSQL("CREATE INDEX IF NOT EXISTS idx_transfers_device_asset_hash ON transfers(device_id, asset_id, expected_sha256)")
                }
            }
            if (oldVersion < 3) {
                runCatching {
                    db.execSQL("CREATE INDEX IF NOT EXISTS idx_transfers_updated_at ON transfers(updated_at_ms DESC)")
                }
            }
            if (oldVersion < 4) {
                runCatching {
                    db.execSQL("ALTER TABLE paired_devices ADD COLUMN e2ee_key_enc TEXT NOT NULL DEFAULT ''")
                }
            }
        }
    }
}
