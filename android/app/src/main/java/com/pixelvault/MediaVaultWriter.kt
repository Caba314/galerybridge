package com.pixelvault

import android.annotation.TargetApi
import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.security.MessageDigest
import java.time.Instant
import java.time.OffsetDateTime
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Verifies assembled chunk SHA-256 and writes media files into device-scoped
 * Pictures/GaleryBridge/<Device> folders via MediaStore.
 */
object MediaVaultWriter {

    private const val ACTION_NEW_PICTURE = "android.hardware.action.NEW_PICTURE"
    private const val ACTION_CAMERA_NEW_PICTURE = "com.android.camera.NEW_PICTURE"
    private const val ACTION_NEW_VIDEO = "android.hardware.action.NEW_VIDEO"

    private val notifyScheduler = Executors.newSingleThreadScheduledExecutor()
    private val scheduleLock = Any()
    private var trailingNotifyFuture: ScheduledFuture<*>? = null
    private var lastWakeAtMs: Long = 0L
    private var lastUploadActivityAtMs: Long = 0L
    private var firstDeferredNotifyAtMs: Long = 0L
    private var lastBatchWarmupAtMs: Long = 0L
    private var pendingNotifyImages: Boolean = false
    private var pendingNotifyVideos: Boolean = false
    private var pendingImageItemUri: Uri? = null
    private var pendingImageMimeType: String? = null
    private var pendingVideoItemUri: Uri? = null
    private var pendingVideoMimeType: String? = null

    private const val APP_OPEN_WAKE_COOLDOWN_MS = 15_000L
    private const val BURST_DEBOUNCE_DELAY_MS = 800L
    private const val MAX_BURST_DEFERRAL_MS = 3_000L

    /**
     * Marks active upload work so Google Photos indexing waits briefly for bursts to finish
     * instead of thrashing eMMC and CPU alongside incoming chunks.
     */
    fun noteUploadActivity() {
        synchronized(scheduleLock) {
            lastUploadActivityAtMs = System.currentTimeMillis()
        }
    }

    /**
     * Wakes the profile-local Google Photos process when the companion iPhone app opens and polls
     * /v1/health, without colliding with active burst transfers.
     */
    fun wakeGooglePhotosOnAppOpen(context: Context) {
        val now = System.currentTimeMillis()
        synchronized(scheduleLock) {
            if (now - lastUploadActivityAtMs < BURST_DEBOUNCE_DELAY_MS) return
            if (now - lastWakeAtMs < APP_OPEN_WAKE_COOLDOWN_MS) return
            lastWakeAtMs = now
        }
        val appCtx = context.applicationContext
        notifyScheduler.execute {
            val resolver = appCtx.contentResolver
            runCatching { resolver.notifyChange(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, null) }
            runCatching { resolver.notifyChange(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, null) }
        }
    }

    sealed class CommitResult {
        data class Success(
            val sha256: String,
            val mediaStoreUri: String,
            val actualRelativePath: String,
        ) : CommitResult()
        data class HashMismatch(val expected: String, val actual: String) : CommitResult()
        data class Error(val httpCode: Int, val message: String) : CommitResult()
    }

    enum class DeleteMediaOutcome {
        DELETED,
        ALREADY_ABSENT,
        FAILED,
    }

    /**
     * Ensures that Pictures/GaleryBridge/<folderName> contains at least one valid image in MediaStore
     * right after pairing so that Google Photos immediately lists the folder under
     * "Backup device folders" without waiting for the first manual photo upload.
     */
    fun ensureDeviceFolderSeedImageAsync(context: Context, folderName: String) {
        val appCtx = context.applicationContext
        notifyScheduler.execute {
            runCatching {
                ensureDeviceFolderSeedImage(appCtx, folderName)
            }
        }
    }

    private fun ensureDeviceFolderSeedImage(context: Context, folderName: String) {
        val cleanFolder = normalizeRelativeFolder("${PixelVaultStore.BASE_MEDIA_FOLDER}/$folderName")
        val resolver = context.contentResolver
        val collection = MediaStore.Images.Media.EXTERNAL_CONTENT_URI

        // Check if this exact folder already has at least one image in MediaStore.
        val bucketName = cleanFolder.substringAfterLast('/')
        val alreadyHasMedia = runCatching {
            val (selection, selectionArgs) = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                "${MediaStore.MediaColumns.RELATIVE_PATH} = ? OR ${MediaStore.MediaColumns.RELATIVE_PATH} = ?" to
                    arrayOf("$cleanFolder/", cleanFolder)
            } else {
                "${MediaStore.Images.Media.BUCKET_DISPLAY_NAME} = ?" to arrayOf(bucketName)
            }
            resolver.query(
                collection,
                arrayOf(MediaStore.MediaColumns._ID),
                selection,
                selectionArgs,
                null,
            )?.use { it.moveToFirst() } ?: false
        }.getOrDefault(false)
        if (alreadyHasMedia) return

        val pngBytes = renderWelcomeSeedPng(bucketName)
        val filename = "GaleryBridge_${bucketName}_Listo.png"
        val nowMs = System.currentTimeMillis()
        val nowSec = nowMs / 1000L

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val insertValues = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, filename)
                put(MediaStore.MediaColumns.MIME_TYPE, "image/png")
                put(MediaStore.MediaColumns.RELATIVE_PATH, cleanFolder)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
                put(MediaStore.MediaColumns.DATE_TAKEN, nowMs)
            }
            val uri = resolver.insert(collection, insertValues) ?: return
            try {
                val stream = resolver.openOutputStream(uri, "w")
                if (stream == null) {
                    runCatching { resolver.delete(uri, null, null) }
                    return
                }
                stream.use { out ->
                    out.write(pngBytes)
                    out.flush()
                }
                val publishValues = ContentValues().apply {
                    put(MediaStore.MediaColumns.IS_PENDING, 0)
                    put(MediaStore.MediaColumns.DATE_MODIFIED, nowSec)
                    put(MediaStore.MediaColumns.SIZE, pngBytes.size.toLong())
                }
                resolver.update(uri, publishValues, null, null)
            } catch (t: Throwable) {
                runCatching { resolver.delete(uri, null, null) }
                throw t
            }
            val path = queryMediaFilePath(resolver, uri)
            val scanned = if (!path.isNullOrBlank()) scanFileBlocking(context, path, "image/png") else null
            triggerImmediateGooglePhotosIndexing(
                context = context,
                itemUri = normalizeToExternalUri(scanned ?: uri, isVideo = false),
                collectionUri = collection,
                filePath = path,
                mimeType = "image/png",
                isVideo = false,
            )
        }
    }

    private fun renderWelcomeSeedPng(deviceLabel: String): ByteArray {
        val width = 800
        val height = 500
        val bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        canvas.drawColor(Color.parseColor("#0B132B"))

        val titlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#5BC0BE")
            textSize = 46f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val bodyPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 30f
        }
        val subPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#B0BEC5")
            textSize = 24f
        }

        canvas.drawText("GaleryBridge · Respaldo Activo", 60f, 150f, titlePaint)
        canvas.drawText("Carpeta vinculada: $deviceLabel", 60f, 240f, bodyPaint)
        canvas.drawText("Activa esta carpeta en tu galería > Copia de seguridad", 60f, 320f, subPaint)
        canvas.drawText("para respaldar automáticamente tus fotos y videos.", 60f, 360f, subPaint)

        val out = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
        bmp.recycle()
        return out.toByteArray()
    }

    fun deleteCommittedMedia(context: Context, mediaStoreUri: String?): DeleteMediaOutcome {
        if (mediaStoreUri.isNullOrBlank()) return DeleteMediaOutcome.ALREADY_ABSENT
        val uri = runCatching { Uri.parse(mediaStoreUri) }.getOrNull()
            ?: return DeleteMediaOutcome.ALREADY_ABSENT

        if (uri.scheme == "file") {
            val path = uri.path ?: return DeleteMediaOutcome.ALREADY_ABSENT
            val file = File(path)
            if (!file.exists()) return DeleteMediaOutcome.ALREADY_ABSENT
            return if (file.delete()) DeleteMediaOutcome.DELETED else DeleteMediaOutcome.FAILED
        }

        val resolver = context.contentResolver
        return try {
            val deletedRows = resolver.delete(uri, null, null)
            if (deletedRows > 0) {
                DeleteMediaOutcome.DELETED
            } else {
                val stillExists = resolver.query(
                    uri,
                    arrayOf(MediaStore.MediaColumns._ID),
                    null,
                    null,
                    null,
                )?.use { cursor -> cursor.moveToFirst() } ?: false
                if (stillExists) DeleteMediaOutcome.FAILED else DeleteMediaOutcome.ALREADY_ABSENT
            }
        } catch (_: SecurityException) {
            DeleteMediaOutcome.FAILED
        } catch (_: IllegalArgumentException) {
            DeleteMediaOutcome.ALREADY_ABSENT
        }
    }

    data class MediaSweepResult(
        val deletedCount: Int,
        val failedCount: Int,
    )

    private fun isSeedPlaceholderName(displayName: String?): Boolean {
        val name = displayName?.lowercase(Locale.US) ?: return false
        return name.endsWith("_listo.png") &&
            (name.startsWith("galerybridge_") || name.startsWith("pixelvault_"))
    }

    fun countLocalVaultMedia(context: Context): Int {
        val resolver = context.contentResolver
        var total = 0
        val collections = listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        )
        for (collection in collections) {
            total += runCatching {
                val (selection, args) = vaultMediaSelection()
                resolver.query(
                    collection,
                    arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME),
                    selection,
                    args,
                    null,
                )?.use { cursor ->
                    val nameIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                    var count = 0
                    while (cursor.moveToNext()) {
                        val name = if (nameIdx >= 0) cursor.getString(nameIdx) else null
                        if (!isSeedPlaceholderName(name)) count++
                    }
                    count
                } ?: 0
            }.getOrDefault(0)
        }
        return total
    }

    fun purgeLocalVaultMedia(context: Context, cutoffMs: Long): MediaSweepResult {
        val resolver = context.contentResolver
        var deletedCount = 0
        var failedCount = 0
        val cutoffSec = if (cutoffMs == Long.MAX_VALUE) Long.MAX_VALUE else cutoffMs / 1000L
        val collections = listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        )
        for (collection in collections) {
            val toDelete = mutableListOf<Pair<Uri, String?>>()
            runCatching {
                val (baseSelection, args) = vaultMediaSelection()
                val selection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    "$baseSelection AND ${MediaStore.MediaColumns.IS_PENDING} = 0"
                } else {
                    baseSelection
                }
                val projection = arrayOf(
                    MediaStore.MediaColumns._ID,
                    MediaStore.MediaColumns.DISPLAY_NAME,
                    MediaStore.MediaColumns.DATE_MODIFIED,
                    MediaStore.MediaColumns.DATE_ADDED,
                    MediaStore.MediaColumns.DATA,
                )
                resolver.query(collection, projection, selection, args, null)?.use { cursor ->
                    val idIdx = cursor.getColumnIndex(MediaStore.MediaColumns._ID)
                    val nameIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                    val modIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
                    val addIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_ADDED)
                    val dataIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                    while (cursor.moveToNext()) {
                        val name = if (nameIdx >= 0) cursor.getString(nameIdx) else null
                        if (isSeedPlaceholderName(name)) continue
                        val modSec = if (modIdx >= 0) cursor.getLong(modIdx) else 0L
                        val addSec = if (addIdx >= 0) cursor.getLong(addIdx) else 0L
                        val effectiveSec = maxOf(modSec, addSec)
                        if (cutoffSec != Long.MAX_VALUE && effectiveSec > cutoffSec) continue
                        val id = if (idIdx >= 0) cursor.getLong(idIdx) else continue
                        val dataPath = if (dataIdx >= 0) cursor.getString(dataIdx) else null
                        val itemUri = android.content.ContentUris.withAppendedId(collection, id)
                        toDelete.add(itemUri to dataPath)
                    }
                }
            }
            for ((itemUri, dataPath) in toDelete) {
                var removed = false
                try {
                    if (resolver.delete(itemUri, null, null) > 0) {
                        removed = true
                    }
                } catch (_: SecurityException) {
                    removed = false
                } catch (_: IllegalArgumentException) {
                    removed = true
                }
                if (!removed && Build.VERSION.SDK_INT < Build.VERSION_CODES.Q && !dataPath.isNullOrBlank()) {
                    val file = File(dataPath)
                    if (!file.exists() || file.delete()) {
                        removed = true
                        runCatching { resolver.delete(itemUri, null, null) }
                    }
                }
                if (removed) {
                    deletedCount++
                } else {
                    failedCount++
                }
            }
            if (deletedCount > 0) {
                runCatching { resolver.notifyChange(collection, null) }
            }
        }
        return MediaSweepResult(deletedCount = deletedCount, failedCount = failedCount)
    }

    private fun vaultMediaSelection(): Pair<String, Array<String>> {
        val basePictures = PixelVaultStore.BASE_MEDIA_FOLDER.trimEnd('/')
        val baseMovies = if (basePictures.startsWith("${Environment.DIRECTORY_PICTURES}/", ignoreCase = true)) {
            Environment.DIRECTORY_MOVIES + basePictures.substring(Environment.DIRECTORY_PICTURES.length)
        } else {
            "${Environment.DIRECTORY_MOVIES}/${basePictures.substringAfterLast('/')}"
        }
        val folders = linkedSetOf(
            "$basePictures/%",
            "$baseMovies/%",
            "Pictures/GaleryBridge/%",
            "Movies/GaleryBridge/%",
            "Pictures/PixelVault/%",
            "Movies/PixelVault/%",
        )
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val col = MediaStore.MediaColumns.RELATIVE_PATH
            val clause = folders.joinToString(" OR ") { "$col LIKE ?" }
            "($clause)" to folders.toTypedArray()
        } else {
            val col = MediaStore.MediaColumns.DATA
            val patterns = folders.map { "%/$it" }
            val clause = patterns.joinToString(" OR ") { "$col LIKE ?" }
            "($clause)" to patterns.toTypedArray()
        }
    }

    fun verifyAndCommit(
        context: Context,
        record: PixelVaultStore.TransferRecord,
        chunkFiles: List<File>,
    ): CommitResult {
        val requestedFolder = normalizeRelativeFolder(record.targetFolder)
        val dateTakenMs = parseIsoTimestampMs(record.createdAt)
        val isVideo = record.mimeType.startsWith("video/", ignoreCase = true)

        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            commitScopedSinglePass(
                context = context,
                resolver = context.contentResolver,
                record = record,
                chunkFiles = chunkFiles,
                isVideo = isVideo,
                dateTakenMs = dateTakenMs,
                relativeFolder = requestedFolder,
            )
        } else {
            val digest = MessageDigest.getInstance("SHA-256")
            val totalBytes = streamChunks(chunkFiles, digest = digest, out = null)
            if (totalBytes != record.byteCount) {
                return CommitResult.Error(
                    400,
                    "Assembled byte count $totalBytes does not match declared ${record.byteCount}",
                )
            }
            val actualSha256 = digest.digest().joinToString("") { "%02x".format(Locale.US, it) }
            if (!actualSha256.equals(record.expectedSha256, ignoreCase = true)) {
                return CommitResult.HashMismatch(
                    expected = record.expectedSha256,
                    actual = actualSha256,
                )
            }
            try {
                val uri = writeLegacyAndScan(
                    context = context,
                    record = record,
                    chunkFiles = chunkFiles,
                    isVideo = isVideo,
                    dateTakenMs = dateTakenMs,
                    relativeFolder = requestedFolder,
                )
                CommitResult.Success(
                    sha256 = actualSha256,
                    mediaStoreUri = uri.toString(),
                    actualRelativePath = requestedFolder,
                )
            } catch (e: SecurityException) {
                CommitResult.Error(
                    500,
                    "Storage permission required to write to $requestedFolder: ${e.message}",
                )
            } catch (e: Exception) {
                CommitResult.Error(
                    500,
                    "Failed writing media to $requestedFolder: ${e.message}",
                )
            }
        }
    }

    @TargetApi(Build.VERSION_CODES.Q)
    private fun commitScopedSinglePass(
        context: Context,
        resolver: ContentResolver,
        record: PixelVaultStore.TransferRecord,
        chunkFiles: List<File>,
        isVideo: Boolean,
        dateTakenMs: Long?,
        relativeFolder: String,
    ): CommitResult {
        // Use EXTERNAL_CONTENT_URI (content://media/external/...) instead of VOLUME_EXTERNAL_PRIMARY
        // (content://media/external_primary/...) so ContentService matches Google Photos'
        // JobScheduler TriggerContentUri observers registered on content://media/external/*.
        val collection = if (isVideo) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }

        var usedFolder = relativeFolder
        val uri: Uri = try {
            try {
                insertScopedMediaRow(resolver, collection, record, usedFolder, dateTakenMs)
            } catch (e: IllegalArgumentException) {
                if (isVideo && usedFolder.startsWith("${Environment.DIRECTORY_PICTURES}/")) {
                    // Some Android 10 builds restrict MediaStore.Video to DCIM or Movies.
                    usedFolder = Environment.DIRECTORY_MOVIES +
                        usedFolder.removePrefix(Environment.DIRECTORY_PICTURES)
                    insertScopedMediaRow(resolver, collection, record, usedFolder, dateTakenMs)
                } else {
                    throw e
                }
            }
        } catch (e: SecurityException) {
            return CommitResult.Error(
                500,
                "Storage permission required to write to $usedFolder: ${e.message}",
            )
        } catch (e: Exception) {
            return CommitResult.Error(
                500,
                "Failed writing media to $usedFolder: ${e.message}",
            )
        }

        try {
            val digest = MessageDigest.getInstance("SHA-256")
            val totalBytes = resolver.openOutputStream(uri, "w")?.use { out ->
                val written = streamChunks(chunkFiles, digest = digest, out = out)
                out.flush()
                written
            } ?: throw IOException("Unable to open MediaStore output stream")

            if (totalBytes != record.byteCount) {
                runCatching { resolver.delete(uri, null, null) }
                return CommitResult.Error(
                    400,
                    "Assembled byte count $totalBytes does not match declared ${record.byteCount}",
                )
            }

            val actualSha256 = digest.digest().joinToString("") { "%02x".format(Locale.US, it) }
            if (!actualSha256.equals(record.expectedSha256, ignoreCase = true)) {
                runCatching { resolver.delete(uri, null, null) }
                return CommitResult.HashMismatch(
                    expected = record.expectedSha256,
                    actual = actualSha256,
                )
            }

            val nowSec = System.currentTimeMillis() / 1000L
            val publish = ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
                put(MediaStore.MediaColumns.DATE_MODIFIED, nowSec)
                put(MediaStore.MediaColumns.SIZE, totalBytes)
            }
            resolver.update(uri, publish, null, null)

            val committedPath = queryMediaFilePath(resolver, uri)
            val finalUri = normalizeToExternalUri(uri, isVideo)

            triggerImmediateGooglePhotosIndexing(
                context = context.applicationContext,
                itemUri = finalUri,
                collectionUri = collection,
                filePath = committedPath,
                mimeType = record.mimeType,
                isVideo = isVideo,
            )

            return CommitResult.Success(
                sha256 = actualSha256,
                mediaStoreUri = finalUri.toString(),
                actualRelativePath = usedFolder,
            )
        } catch (e: SecurityException) {
            runCatching { resolver.delete(uri, null, null) }
            return CommitResult.Error(
                500,
                "Storage permission required to write to $usedFolder: ${e.message}",
            )
        } catch (e: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            return CommitResult.Error(
                500,
                "Failed writing media to $usedFolder: ${e.message}",
            )
        }
    }

    @TargetApi(Build.VERSION_CODES.Q)
    private fun insertScopedMediaRow(
        resolver: ContentResolver,
        collection: Uri,
        record: PixelVaultStore.TransferRecord,
        relativeFolder: String,
        dateTakenMs: Long?,
    ): Uri {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, record.filename)
            put(MediaStore.MediaColumns.MIME_TYPE, record.mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativeFolder)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
            if (dateTakenMs != null) {
                put(MediaStore.MediaColumns.DATE_TAKEN, dateTakenMs)
            }
        }
        return resolver.insert(collection, values)
            ?: throw IOException("MediaStore insert returned null")
    }

    @Suppress("DEPRECATION")
    private fun writeLegacyAndScan(
        context: Context,
        record: PixelVaultStore.TransferRecord,
        chunkFiles: List<File>,
        isVideo: Boolean,
        dateTakenMs: Long?,
        relativeFolder: String,
    ): Uri {
        val picturesDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
        val subPath = relativeFolder
            .removePrefix("${Environment.DIRECTORY_PICTURES}/")
            .ifBlank { "GaleryBridge" }
        val vaultDir = File(picturesDir, subPath)
        if (!vaultDir.exists() && !vaultDir.mkdirs()) {
            throw IOException("Unable to create $relativeFolder directory")
        }

        val target = resolveUniqueLegacyFile(vaultDir, record.filename)
        try {
            FileOutputStream(target).use { out ->
                streamChunks(chunkFiles, digest = null, out = out)
                out.fd.sync()
            }

            if (dateTakenMs != null) {
                target.setLastModified(dateTakenMs)
            }

            val collection = if (isVideo) {
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            } else {
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            }
            val scannedUri = scanFileBlocking(context, target.absolutePath, record.mimeType)
            val finalUri = if (scannedUri != null) {
                normalizeToExternalUri(scannedUri, isVideo)
            } else {
                val values = ContentValues().apply {
                    put(MediaStore.MediaColumns.DATA, target.absolutePath)
                    put(MediaStore.MediaColumns.DISPLAY_NAME, target.name)
                    put(MediaStore.MediaColumns.MIME_TYPE, record.mimeType)
                }
                context.contentResolver.insert(collection, values) ?: Uri.fromFile(target)
            }
            triggerImmediateGooglePhotosIndexing(
                context = context.applicationContext,
                itemUri = finalUri,
                collectionUri = collection,
                filePath = target.absolutePath,
                mimeType = record.mimeType,
                isVideo = isVideo,
            )
            return finalUri
        } catch (t: Throwable) {
            target.delete()
            throw t
        }
    }

    @Suppress("DEPRECATION")
    private fun queryMediaFilePath(resolver: ContentResolver, uri: Uri): String? {
        return runCatching {
            resolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.DATA),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        }.getOrNull()
    }

    private fun normalizeToExternalUri(uri: Uri, isVideo: Boolean): Uri {
        val id = uri.lastPathSegment?.toLongOrNull() ?: return uri
        val base = if (isVideo) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        return Uri.withAppendedPath(base, id.toString())
    }

    private val copyBufferLocal = ThreadLocal.withInitial { ByteArray(128 * 1024) }

    @Suppress("DEPRECATION")
    private fun triggerImmediateGooglePhotosIndexing(
        context: Context,
        itemUri: Uri,
        collectionUri: Uri,
        filePath: String?,
        mimeType: String,
        isVideo: Boolean,
    ) {
        val appCtx = context.applicationContext
        val resolver = appCtx.contentResolver
        val filesUri = MediaStore.Files.getContentUri("external")

        // Immediate lightweight notification on the committed item URI so MediaStore observers
        // (Gallery / cloud backup) start indexing right away instead of waiting for burst debounce.
        runCatching { resolver.notifyChange(itemUri, null) }

        if (!filePath.isNullOrBlank()) {
            runCatching {
                MediaScannerConnection.scanFile(
                    appCtx,
                    arrayOf(filePath),
                    arrayOf(mimeType),
                    null,
                )
            }
        }

        val now = System.currentTimeMillis()
        val shouldFlushNow: Boolean
        synchronized(scheduleLock) {
            lastUploadActivityAtMs = now
            if (isVideo) {
                pendingNotifyVideos = true
                pendingVideoItemUri = itemUri
                pendingVideoMimeType = mimeType
            } else {
                pendingNotifyImages = true
                pendingImageItemUri = itemUri
                pendingImageMimeType = mimeType
            }
            if (firstDeferredNotifyAtMs == 0L) {
                firstDeferredNotifyAtMs = now
            }
            shouldFlushNow = (now - firstDeferredNotifyAtMs) >= MAX_BURST_DEFERRAL_MS &&
                (now - lastBatchWarmupAtMs) >= MAX_BURST_DEFERRAL_MS

            if (shouldFlushNow) {
                firstDeferredNotifyAtMs = 0L
                lastBatchWarmupAtMs = now
            }

            trailingNotifyFuture?.cancel(false)
            trailingNotifyFuture = notifyScheduler.schedule(
                {
                    flushGooglePhotosIndexing(
                        context = appCtx,
                        resolver = resolver,
                        filesUri = filesUri,
                    )
                },
                BURST_DEBOUNCE_DELAY_MS,
                TimeUnit.MILLISECONDS,
            )
        }

        if (shouldFlushNow) {
            notifyScheduler.execute {
                flushGooglePhotosIndexing(
                    context = appCtx,
                    resolver = resolver,
                    filesUri = filesUri,
                )
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun flushGooglePhotosIndexing(
        context: Context,
        resolver: ContentResolver,
        filesUri: Uri,
    ) {
        val notifyImages: Boolean
        val notifyVideos: Boolean
        val imgUri: Uri?
        val imgMime: String?
        val vidUri: Uri?
        val vidMime: String?
        synchronized(scheduleLock) {
            firstDeferredNotifyAtMs = 0L
            lastBatchWarmupAtMs = System.currentTimeMillis()
            notifyImages = pendingNotifyImages
            notifyVideos = pendingNotifyVideos
            imgUri = pendingImageItemUri
            imgMime = pendingImageMimeType
            vidUri = pendingVideoItemUri
            vidMime = pendingVideoMimeType
            pendingNotifyImages = false
            pendingNotifyVideos = false
            pendingImageItemUri = null
            pendingImageMimeType = null
            pendingVideoItemUri = null
            pendingVideoMimeType = null
        }

        if (notifyImages) {
            imgUri?.let { uri ->
                runCatching { resolver.notifyChange(uri, null) }
            }
            runCatching { resolver.notifyChange(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, null) }
            if (imgUri != null && !imgMime.isNullOrBlank()) {
                runCatching {
                    context.sendBroadcast(
                        Intent(ACTION_NEW_PICTURE).apply {
                            setDataAndType(imgUri, imgMime)
                        },
                    )
                }
                runCatching {
                    context.sendBroadcast(
                        Intent(ACTION_CAMERA_NEW_PICTURE).apply {
                            setDataAndType(imgUri, imgMime)
                        },
                    )
                }
            }
        }

        if (notifyVideos) {
            vidUri?.let { uri ->
                runCatching { resolver.notifyChange(uri, null) }
            }
            runCatching { resolver.notifyChange(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, null) }
            if (vidUri != null && !vidMime.isNullOrBlank()) {
                runCatching {
                    context.sendBroadcast(
                        Intent(ACTION_NEW_VIDEO).apply {
                            setDataAndType(vidUri, vidMime)
                        },
                    )
                }
            }
        }

        runCatching { resolver.notifyChange(filesUri, null) }
    }

    private fun streamChunks(
        chunkFiles: List<File>,
        digest: MessageDigest?,
        out: OutputStream?,
    ): Long {
        val buffer = copyBufferLocal.get() ?: ByteArray(128 * 1024)
        var totalBytes = 0L
        for (chunk in chunkFiles) {
            FileInputStream(chunk).use { input ->
                while (true) {
                    val read = input.read(buffer)
                    if (read == -1) break
                    digest?.update(buffer, 0, read)
                    out?.write(buffer, 0, read)
                    totalBytes += read.toLong()
                }
            }
        }
        return totalBytes
    }

    private fun normalizeRelativeFolder(raw: String): String {
        val safeSegments = raw.replace('\\', '/')
            .split('/')
            .map { it.trim() }
            .filter { it.isNotEmpty() && it != "." && it != ".." }
        return if (safeSegments.size >= 2) {
            safeSegments.joinToString("/")
        } else {
            PixelVaultStore.BASE_MEDIA_FOLDER
        }
    }

    private fun resolveUniqueLegacyFile(dir: File, filename: String): File {
        var candidate = File(dir, filename)
        if (!candidate.exists()) return candidate
        val dot = filename.lastIndexOf('.')
        val stem = if (dot > 0) filename.substring(0, dot) else filename
        val ext = if (dot > 0) filename.substring(dot) else ""
        var counter = 1
        while (candidate.exists()) {
            candidate = File(dir, "${stem}_$counter$ext")
            counter++
        }
        return candidate
    }

    private fun scanFileBlocking(context: Context, path: String, mimeType: String): Uri? {
        var resultUri: Uri? = null
        val latch = CountDownLatch(1)
        MediaScannerConnection.scanFile(
            context.applicationContext,
            arrayOf(path),
            arrayOf(mimeType),
        ) { _, uri ->
            resultUri = uri
            latch.countDown()
        }
        latch.await(3, TimeUnit.SECONDS)
        return resultUri
    }

    private fun parseIsoTimestampMs(raw: String): Long? {
        if (raw.isBlank()) return null
        return runCatching { Instant.parse(raw).toEpochMilli() }.getOrNull()
            ?: runCatching { OffsetDateTime.parse(raw).toInstant().toEpochMilli() }.getOrNull()
    }
}
