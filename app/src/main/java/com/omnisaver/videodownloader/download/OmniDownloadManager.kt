package com.omnisaver.videodownloader.download

import android.annotation.SuppressLint
import android.app.DownloadManager
import android.content.Context
import android.database.Cursor
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Environment
import com.omnisaver.videodownloader.model.DownloadProgressState
import com.omnisaver.videodownloader.model.ExtractedMediaInfo
import com.omnisaver.videodownloader.model.MediaOption
import com.omnisaver.videodownloader.model.MediaType
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.util.concurrent.TimeUnit

class OmniDownloadManager(private val context: Context) {

    companion object {
        private const val DEFAULT_USER_AGENT =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        private const val POLL_INTERVAL_MS = 300L
    }

    private val downloadManager: DownloadManager by lazy {
        context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
    }

    private val httpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(25, TimeUnit.SECONDS)
            .readTimeout(90, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
            .build()
    }

    private fun foldVietnameseToAscii(input: String): String {
        val replacedD = input.replace('đ', 'd').replace('Đ', 'D')
        val normalized = java.text.Normalizer.normalize(replacedD, java.text.Normalizer.Form.NFD)
        return Regex("\\p{InCombiningDiacriticalMarks}+").replace(normalized, "")
    }

    private fun extractStreamUniqueToken(urlString: String): String {
        val efgMatch = Regex("""[?&]efg=([^&"'\s]+)""").find(urlString)?.groupValues?.getOrNull(1)
        if (!efgMatch.isNullOrBlank()) {
            val urlDecoded = runCatching { java.net.URLDecoder.decode(efgMatch, "UTF-8") }.getOrDefault(efgMatch)
            val jsonStr = runCatching {
                val cleanB64 = urlDecoded.trimEnd('=')
                val padded = cleanB64 + "=".repeat((4 - cleanB64.length % 4) % 4)
                val bytes = try {
                    android.util.Base64.decode(padded, android.util.Base64.URL_SAFE or android.util.Base64.NO_WRAP)
                } catch (_: Exception) {
                    android.util.Base64.decode(padded, android.util.Base64.DEFAULT)
                }
                String(bytes, Charsets.UTF_8)
            }.getOrNull()
            if (!jsonStr.isNullOrBlank()) {
                val vid = runCatching { org.json.JSONObject(jsonStr).optString("video_id", "").trim() }.getOrNull()
                if (!vid.isNullOrBlank() && vid != "0") {
                    return vid.takeLast(5).padStart(5, '0')
                }
            }
        }
        val basePath = urlString.substringBefore('?').ifBlank { urlString }
        var hash = 5381UL
        for (byte in basePath.toByteArray(Charsets.UTF_8)) {
            hash = (hash shl 5) + hash + (byte.toUByte().toULong())
        }
        return (hash % 100_000UL).toString().padStart(5, '0')
    }

    fun buildFileName(mediaInfo: ExtractedMediaInfo, option: MediaOption): String {
        val sanitizedTitle = foldVietnameseToAscii(mediaInfo.title)
            .replace(Regex("[^A-Za-z0-9]+"), "_")
            .trim('_')
            .take(32)
            .trimEnd('_')
            .ifBlank { "Media" }

        val cleanedLabel = option.qualityLabel
            .replace(Regex("""\s*\((?:MP4|JPG|JPEG|PNG|M4A|MP3|Cover)\)\s*$""", RegexOption.IGNORE_CASE), "")
        val fallbackQuality = when (option.mediaType) {
            MediaType.VIDEO -> "Video"
            MediaType.IMAGE -> "Anh"
            MediaType.AUDIO -> "Audio"
        }
        val sanitizedQuality = foldVietnameseToAscii(cleanedLabel)
            .replace(Regex("[^A-Za-z0-9]+"), "_")
            .trim('_')
            .take(26)
            .trimEnd('_')
            .ifBlank { fallbackQuality }

        val streamToken = extractStreamUniqueToken(option.url)

        val extension = option.extension.trim().trimStart('.').lowercase(java.util.Locale.ROOT).ifBlank {
            when (option.mediaType) {
                MediaType.VIDEO -> "mp4"
                MediaType.AUDIO -> "mp3"
                MediaType.IMAGE -> "jpg"
            }
        }

        return "${mediaInfo.platform.folderName}_${sanitizedTitle}_${sanitizedQuality}_${streamToken}.$extension"
    }

    fun getTargetFile(
        mediaInfo: ExtractedMediaInfo,
        fileName: String,
        saveToPrivateVault: Boolean = false
    ): File {
        val rootDir = if (saveToPrivateVault) {
            File(context.filesDir, "PrivateVault")
        } else {
            File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "OmniSaver")
        }
        val targetFile = File(rootDir, "${mediaInfo.platform.folderName}/$fileName")
        targetFile.parentFile?.mkdirs()
        return targetFile
    }

    fun enqueueDownload(
        mediaInfo: ExtractedMediaInfo,
        option: MediaOption,
        fileName: String = buildFileName(mediaInfo, option),
        saveToPrivateVault: Boolean = false
    ): Long {
        getTargetFile(mediaInfo, fileName, saveToPrivateVault)

        // Route Private Vault downloads and DASH Full HD Video+Audio pairs through our OkHttp retry pipeline
        if (saveToPrivateVault || (!option.audioUrl.isNullOrBlank() && option.mediaType == MediaType.VIDEO)) {
            return -System.currentTimeMillis()
        }

        val request = DownloadManager.Request(Uri.parse(option.url)).apply {
            addRequestHeader(
                "Accept",
                if (option.mediaType == MediaType.IMAGE) "image/jpeg,image/png,image/*;q=0.9,*/*;q=0.8" else "*/*"
            )
            addRequestHeader("Accept-Language", "en-US,en;q=0.9,vi;q=0.8")
            if (option.mediaType != MediaType.IMAGE) {
                addRequestHeader("Origin", mediaInfo.platform.origin)
            }
            addRequestHeader("Referer", mediaInfo.platform.referer)
            addRequestHeader("Sec-Fetch-Dest", if (option.mediaType == MediaType.IMAGE) "image" else "empty")
            addRequestHeader("Sec-Fetch-Mode", if (option.mediaType == MediaType.IMAGE) "no-cors" else "cors")
            addRequestHeader("Sec-Fetch-Site", "cross-site")
            addRequestHeader("User-Agent", DEFAULT_USER_AGENT)

            option.customHeaders.forEach { (key, value) ->
                if (option.mediaType == MediaType.IMAGE && key.equals("Origin", ignoreCase = true)) {
                    return@forEach
                }
                addRequestHeader(key, value)
            }

            setTitle(fileName)
            setDescription("Đang tải từ ${mediaInfo.platform.displayName}...")
            setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
            setAllowedOverMetered(true)
            setAllowedOverRoaming(true)
            setDestinationInExternalPublicDir(
                Environment.DIRECTORY_DOWNLOADS,
                "OmniSaver/${mediaInfo.platform.folderName}/$fileName"
            )
        }

        return downloadManager.enqueue(request)
    }

    private suspend fun executeRequestWithRetry(
        request: Request,
        maxAttempts: Int = 3
    ): okhttp3.Response {
        var lastError: Exception? = null
        for (attempt in 1..maxAttempts) {
            try {
                val resp = httpClient.newCall(request).execute()
                if (resp.isSuccessful) {
                    return resp
                }
                val code = resp.code
                val retryable = code == 429 || code in 500..599
                resp.close()
                if (!retryable || attempt == maxAttempts) {
                    throw IllegalStateException("Máy chủ trả về mã lỗi HTTP $code")
                }
            } catch (e: Exception) {
                lastError = e
                if (attempt == maxAttempts) break
            }
            delay(1500L * attempt)
        }
        throw lastError ?: IllegalStateException("Kết nối mạng bị gián đoạn sau $maxAttempts lần thử.")
    }

    fun observeDownloadProgress(
        downloadId: Long,
        mediaInfo: ExtractedMediaInfo,
        option: MediaOption,
        fileName: String,
        saveToPrivateVault: Boolean = false
    ): Flow<DownloadProgressState> = flow {
        // Direct OkHttp Pipeline with Auto-Retry: handles both DASH Video+Audio Muxing & Private Vault streams
        if (downloadId < 0L || saveToPrivateVault || (!option.audioUrl.isNullOrBlank() && option.mediaType == MediaType.VIDEO)) {
            val targetFile = getTargetFile(mediaInfo, fileName, saveToPrivateVault)
            val isDashPair = !option.audioUrl.isNullOrBlank() && option.mediaType == MediaType.VIDEO
            val cacheDir = File(context.externalCacheDir ?: context.cacheDir, "dash_mux")
            if (!cacheDir.exists()) cacheDir.mkdirs()

            val ts = System.currentTimeMillis()
            val tempVideoFile = File(cacheDir, "dash_video_$ts.mp4")
            val tempAudioFile = File(cacheDir, "dash_audio_$ts.m4a")

            try {
                if (!isDashPair) {
                    // Single-stream OkHttp download with auto-retry (used by Private Vault)
                    val reqBuilder = Request.Builder()
                        .url(option.url)
                        .header("User-Agent", DEFAULT_USER_AGENT)
                        .header(
                            "Accept",
                            if (option.mediaType == MediaType.IMAGE) "image/jpeg,image/png,image/*;q=0.9,*/*;q=0.8" else "*/*"
                        )
                        .header("Referer", mediaInfo.platform.referer)
                    if (option.mediaType != MediaType.IMAGE) {
                        reqBuilder.header("Origin", mediaInfo.platform.origin)
                    }
                    option.customHeaders.forEach { (k, v) ->
                        if (option.mediaType == MediaType.IMAGE && k.equals("Origin", ignoreCase = true)) return@forEach
                        reqBuilder.header(k, v)
                    }

                    executeRequestWithRetry(reqBuilder.build()).use { resp ->
                        val body = resp.body ?: throw IllegalStateException("Tệp tải xuống rỗng.")
                        val totalBytes = body.contentLength().coerceAtLeast(0L)
                        var downloaded = 0L
                        if (targetFile.exists()) targetFile.delete()
                        body.byteStream().use { input ->
                            FileOutputStream(targetFile).use { output ->
                                val buf = ByteArray(32 * 1024)
                                var read: Int
                                var lastEmitTime = 0L
                                while (input.read(buf).also { read = it } != -1) {
                                    output.write(buf, 0, read)
                                    downloaded += read
                                    val now = System.currentTimeMillis()
                                    if (now - lastEmitTime >= 180L) {
                                        lastEmitTime = now
                                        val pct = if (totalBytes > 0L) ((downloaded * 100L) / totalBytes).toInt().coerceIn(1, 99) else 50
                                        emit(DownloadProgressState.Running(downloadId, fileName, downloaded, totalBytes, pct))
                                    }
                                }
                                output.flush()
                            }
                        }
                    }

                    if (option.mediaType == MediaType.VIDEO && !isValidMp4ContainerFile(targetFile)) {
                        runCatching { targetFile.delete() }
                        throw IllegalStateException("Tệp video tải về không hợp lệ (có thể cần đăng nhập lại).")
                    }
                } else {
                    var videoTotalBytes = 0L
                    var videoDownloaded = 0L

                    // 1. Download DASH Video track (0% -> 82%) with retry
                    val videoReqBuilder = Request.Builder()
                        .url(option.url)
                        .header("User-Agent", DEFAULT_USER_AGENT)
                        .header("Accept", "*/*")
                        .header("Origin", mediaInfo.platform.origin)
                        .header("Referer", mediaInfo.platform.referer)
                    option.customHeaders.forEach { (k, v) -> videoReqBuilder.header(k, v) }

                    executeRequestWithRetry(videoReqBuilder.build()).use { resp ->
                        val body = resp.body ?: throw IllegalStateException("Luồng Video Full HD trống.")
                        videoTotalBytes = body.contentLength().coerceAtLeast(0L)

                        body.byteStream().use { input ->
                            FileOutputStream(tempVideoFile).use { output ->
                                val buf = ByteArray(32 * 1024)
                                var read: Int
                                var lastEmitTime = 0L
                                while (input.read(buf).also { read = it } != -1) {
                                    output.write(buf, 0, read)
                                    videoDownloaded += read
                                    val now = System.currentTimeMillis()
                                    if (now - lastEmitTime >= 180L) {
                                        lastEmitTime = now
                                        val pct = if (videoTotalBytes > 0L) {
                                            ((videoDownloaded * 82L) / videoTotalBytes).toInt().coerceIn(1, 82)
                                        } else {
                                            40
                                        }
                                        emit(
                                            DownloadProgressState.Running(
                                                downloadId = downloadId,
                                                fileName = fileName,
                                                bytesDownloaded = videoDownloaded,
                                                totalBytes = videoTotalBytes,
                                                progressPercent = pct
                                            )
                                        )
                                    }
                                }
                                output.flush()
                            }
                        }
                    }

                    if (!isValidMp4ContainerFile(tempVideoFile)) {
                        throw IllegalStateException("Luồng video Story không hợp lệ hoặc Facebook yêu cầu đăng nhập lại qua Trình duyệt Riêng tư.")
                    }

                    // 2. Download DASH Audio track (82% -> 95%) with retry
                    val audioUrl = option.audioUrl
                    var audioDownloaded = 0L
                    if (!audioUrl.isNullOrBlank()) {
                        val audioReqBuilder = Request.Builder()
                            .url(audioUrl)
                            .header("User-Agent", DEFAULT_USER_AGENT)
                            .header("Accept", "*/*")
                            .header("Origin", mediaInfo.platform.origin)
                            .header("Referer", mediaInfo.platform.referer)
                        option.customHeaders.forEach { (k, v) -> audioReqBuilder.header(k, v) }

                        runCatching {
                            executeRequestWithRetry(audioReqBuilder.build()).use { resp ->
                                val body = resp.body
                                val audioTotal = body?.contentLength()?.coerceAtLeast(0L) ?: 0L
                                body?.byteStream()?.use { input ->
                                    FileOutputStream(tempAudioFile).use { output ->
                                        val buf = ByteArray(32 * 1024)
                                        var read: Int
                                        while (input.read(buf).also { read = it } != -1) {
                                            output.write(buf, 0, read)
                                            audioDownloaded += read
                                            val pct = if (audioTotal > 0L) {
                                                82 + ((audioDownloaded * 13L) / audioTotal).toInt().coerceIn(0, 13)
                                            } else {
                                                90
                                            }
                                            emit(
                                                DownloadProgressState.Running(
                                                    downloadId = downloadId,
                                                    fileName = fileName,
                                                    bytesDownloaded = videoDownloaded + audioDownloaded,
                                                    totalBytes = if (videoTotalBytes > 0L) videoTotalBytes + audioTotal else -1L,
                                                    progressPercent = pct
                                                )
                                            )
                                        }
                                        output.flush()
                                    }
                                }
                            }
                        }
                    }

                    // 3. Mux Video + Audio into final MP4 (95% -> 100%)
                    emit(
                        DownloadProgressState.Running(
                            downloadId = downloadId,
                            fileName = fileName,
                            bytesDownloaded = videoDownloaded + audioDownloaded,
                            totalBytes = videoDownloaded + audioDownloaded,
                            progressPercent = 96
                        )
                    )

                    if (targetFile.exists()) targetFile.delete()
                    val muxSuccess = if (isValidMp4ContainerFile(tempAudioFile)) {
                        val isoSuccess = runCatching {
                            muxIsoBmffFragmentedMp4(tempVideoFile, tempAudioFile, targetFile)
                        }.getOrDefault(false)

                        if (isoSuccess && isValidMp4ContainerFile(targetFile)) {
                            true
                        } else {
                            if (targetFile.exists()) targetFile.delete()
                            runCatching {
                                muxDashVideoAndAudio(tempVideoFile, tempAudioFile, targetFile)
                            }.getOrDefault(false) && isValidMp4ContainerFile(targetFile)
                        }
                    } else {
                        false
                    }

                    if (!muxSuccess || !targetFile.exists() || targetFile.length() < 1024L) {
                        if (targetFile.exists()) targetFile.delete()
                        tempVideoFile.copyTo(targetFile, overwrite = true)
                    }
                }

                if (!saveToPrivateVault) {
                    val resolvedMime = when (option.mediaType) {
                        MediaType.IMAGE -> if (fileName.endsWith(".png", ignoreCase = true)) "image/png" else "image/jpeg"
                        MediaType.AUDIO -> if (fileName.endsWith(".m4a", ignoreCase = true)) "audio/mp4" else "audio/mpeg"
                        MediaType.VIDEO -> "video/mp4"
                    }
                    MediaScannerConnection.scanFile(
                        context,
                        arrayOf(targetFile.absolutePath),
                        arrayOf(resolvedMime),
                        null
                    )
                }

                emit(
                    DownloadProgressState.Completed(
                        downloadId = downloadId,
                        filePath = targetFile.absolutePath,
                        fileName = fileName,
                        mediaInfo = mediaInfo,
                        option = option
                    )
                )
            } catch (e: Exception) {
                emit(
                    DownloadProgressState.Failed(
                        downloadId = downloadId,
                        reason = "Tải xuống thất bại: ${e.message}"
                    )
                )
            } finally {
                runCatching { tempVideoFile.delete() }
                runCatching { tempAudioFile.delete() }
            }
            return@flow
        }

        val query = DownloadManager.Query().setFilterById(downloadId)
        var isFinished = false

        while (!isFinished) {
            val cursor: Cursor? = downloadManager.query(query)
            if (cursor == null || !cursor.moveToFirst()) {
                cursor?.close()
                emit(DownloadProgressState.Failed(downloadId, "Tải xuống thất bại (Mã lỗi: Hủy hoặc không tồn tại)"))
                break
            }

            cursor.use { c ->
                val statusIndex = c.getColumnIndex(DownloadManager.COLUMN_STATUS)
                val reasonIndex = c.getColumnIndex(DownloadManager.COLUMN_REASON)
                val downloadedIndex = c.getColumnIndex(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)
                val totalIndex = c.getColumnIndex(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)

                val status = if (statusIndex >= 0) c.getInt(statusIndex) else DownloadManager.STATUS_RUNNING
                val reason = if (reasonIndex >= 0) c.getInt(reasonIndex) else 0
                val bytesDownloaded = if (downloadedIndex >= 0) c.getLong(downloadedIndex).coerceAtLeast(0L) else 0L
                val totalBytes = if (totalIndex >= 0) c.getLong(totalIndex) else -1L

                val progressPercent = if (totalBytes > 0L) {
                    ((bytesDownloaded * 100L) / totalBytes).toInt().coerceIn(0, 100)
                } else {
                    0
                }

                when (status) {
                    DownloadManager.STATUS_SUCCESSFUL -> {
                        val targetFile = getTargetFile(mediaInfo, fileName)
                        if (option.mediaType == MediaType.VIDEO && !isValidMp4ContainerFile(targetFile)) {
                            runCatching { targetFile.delete() }
                            emit(
                                DownloadProgressState.Failed(
                                    downloadId = downloadId,
                                    reason = "Tệp video tải về không hợp lệ (có thể link đã hết hạn hoặc cần đăng nhập lại)."
                                )
                            )
                            isFinished = true
                            return@use
                        }
                        val resolvedMime = when (option.mediaType) {
                            MediaType.IMAGE -> if (fileName.endsWith(".png", ignoreCase = true)) "image/png" else "image/jpeg"
                            MediaType.AUDIO -> if (fileName.endsWith(".m4a", ignoreCase = true)) "audio/mp4" else "audio/mpeg"
                            MediaType.VIDEO -> "video/mp4"
                        }
                        if (option.mediaType == MediaType.IMAGE && android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q && targetFile.exists()) {
                            runCatching {
                                val values = android.content.ContentValues().apply {
                                    put(android.provider.MediaStore.Images.Media.DISPLAY_NAME, fileName)
                                    put(android.provider.MediaStore.Images.Media.MIME_TYPE, resolvedMime)
                                    put(
                                        android.provider.MediaStore.Images.Media.RELATIVE_PATH,
                                        "${Environment.DIRECTORY_PICTURES}/OmniSaver"
                                    )
                                    put(android.provider.MediaStore.Images.Media.IS_PENDING, 1)
                                }
                                val resolver = context.contentResolver
                                val imgUri = resolver.insert(android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                                if (imgUri != null) {
                                    resolver.openOutputStream(imgUri)?.use { out ->
                                        targetFile.inputStream().use { inp -> inp.copyTo(out) }
                                    }
                                    values.clear()
                                    values.put(android.provider.MediaStore.Images.Media.IS_PENDING, 0)
                                    resolver.update(imgUri, values, null, null)
                                }
                            }
                        }
                        MediaScannerConnection.scanFile(
                            context,
                            arrayOf(targetFile.absolutePath),
                            arrayOf(resolvedMime),
                            null
                        )
                        emit(
                            DownloadProgressState.Completed(
                                downloadId = downloadId,
                                filePath = targetFile.absolutePath,
                                fileName = fileName,
                                mediaInfo = mediaInfo,
                                option = option
                            )
                        )
                        isFinished = true
                    }

                    DownloadManager.STATUS_FAILED -> {
                        emit(
                            DownloadProgressState.Failed(
                                downloadId = downloadId,
                                reason = "Tải xuống thất bại (Mã lỗi: $reason)"
                            )
                        )
                        isFinished = true
                    }

                    else -> {
                        emit(
                            DownloadProgressState.Running(
                                downloadId = downloadId,
                                fileName = fileName,
                                bytesDownloaded = bytesDownloaded,
                                totalBytes = totalBytes,
                                progressPercent = progressPercent
                            )
                        )
                    }
                }
            }

            if (!isFinished) {
                delay(POLL_INTERVAL_MS)
            }
        }
    }.flowOn(Dispatchers.IO)

    /**
     * Remuxes a DASH Video track (.mp4) and DASH Audio track (.m4a) into a single MP4 file
     * without re-encoding, using Android's hardware-native MediaExtractor and MediaMuxer.
     */
    @SuppressLint("WrongConstant")
    private fun muxDashVideoAndAudio(videoFile: File, audioFile: File, outputFile: File): Boolean {
        val videoExtractor = MediaExtractor()
        val audioExtractor = MediaExtractor()
        var muxer: MediaMuxer? = null

        try {
            videoExtractor.setDataSource(videoFile.absolutePath)
            var videoTrackIndex = -1
            var videoFormat: MediaFormat? = null
            for (i in 0 until videoExtractor.trackCount) {
                val format = videoExtractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME).orEmpty()
                if (mime.startsWith("video/")) {
                    videoTrackIndex = i
                    videoFormat = format
                    break
                }
            }
            if (videoTrackIndex < 0 || videoFormat == null) return false

            audioExtractor.setDataSource(audioFile.absolutePath)
            var audioTrackIndex = -1
            var audioFormat: MediaFormat? = null
            for (i in 0 until audioExtractor.trackCount) {
                val format = audioExtractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME).orEmpty()
                if (mime.startsWith("audio/")) {
                    audioTrackIndex = i
                    audioFormat = format
                    break
                }
            }
            if (audioTrackIndex < 0 || audioFormat == null) return false

            videoExtractor.selectTrack(videoTrackIndex)
            audioExtractor.selectTrack(audioTrackIndex)

            muxer = MediaMuxer(outputFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            if (videoFormat.containsKey(MediaFormat.KEY_ROTATION)) {
                runCatching {
                    muxer.setOrientationHint(videoFormat.getInteger(MediaFormat.KEY_ROTATION))
                }
            }

            val outVideoTrack = muxer.addTrack(videoFormat)
            val outAudioTrack = muxer.addTrack(audioFormat)
            muxer.start()

            val buffer = ByteBuffer.allocateDirect(2 * 1024 * 1024)
            val bufferInfo = MediaCodec.BufferInfo()

            var lastVideoPts = -1L
            while (true) {
                val sampleSize = videoExtractor.readSampleData(buffer, 0)
                if (sampleSize < 0) break
                val sampleTime = videoExtractor.sampleTime.coerceAtLeast(0L)
                bufferInfo.offset = 0
                bufferInfo.size = sampleSize
                bufferInfo.presentationTimeUs = if (sampleTime <= lastVideoPts) lastVideoPts + 1L else sampleTime
                lastVideoPts = bufferInfo.presentationTimeUs
                bufferInfo.flags = videoExtractor.sampleFlags
                muxer.writeSampleData(outVideoTrack, buffer, bufferInfo)
                videoExtractor.advance()
            }

            var lastAudioPts = -1L
            while (true) {
                val sampleSize = audioExtractor.readSampleData(buffer, 0)
                if (sampleSize < 0) break
                val sampleTime = audioExtractor.sampleTime.coerceAtLeast(0L)
                bufferInfo.offset = 0
                bufferInfo.size = sampleSize
                bufferInfo.presentationTimeUs = if (sampleTime <= lastAudioPts) lastAudioPts + 1L else sampleTime
                lastAudioPts = bufferInfo.presentationTimeUs
                bufferInfo.flags = audioExtractor.sampleFlags
                muxer.writeSampleData(outAudioTrack, buffer, bufferInfo)
                audioExtractor.advance()
            }

            muxer.stop()
            return outputFile.exists() && outputFile.length() > 1024L
        } finally {
            runCatching { muxer?.release() }
            runCatching { videoExtractor.release() }
            runCatching { audioExtractor.release() }
        }
    }


    private class Fmp4ChunkRun(
        val sourceOffset: Long,
        val byteLength: Int,
        val sampleCount: Int
    )

    private class ParsedFmp4Track {
        var ftypBox: ByteArray? = null
        var mvhdBox: ByteArray? = null
        var tkhdBox: ByteArray? = null
        var mdhdBox: ByteArray? = null
        var hdlrBox: ByteArray? = null
        var mediaHeaderBox: ByteArray? = null
        var dinfBox: ByteArray? = null
        var stsdBox: ByteArray? = null
        var mvhdTimescale: Long = 0L
        var mdhdTimescale: Long = 0L
        var defaultSampleDescIndex: Long = 1L
        var defaultSampleDuration: Long = 0L
        var defaultSampleSize: Long = 0L
        var defaultSampleFlags: Long = 0L
        val sampleDurations = ArrayList<Long>()
        val sampleSizes = ArrayList<Long>()
        val sampleFlags = ArrayList<Long>()
        val sampleCtsOffsets = ArrayList<Int>()
        val chunks = ArrayList<Fmp4ChunkRun>()
        var totalDuration: Long = 0L
        var totalDataBytes: Long = 0L
    }

    /**
     * Codec-agnostic ISO-BMFF Fragmented MP4 (fMP4 / CMAF) De-fragmenting & Track Muxer.
     * Combines a DASH Video fMP4 (`av01` AV1, `vp09` VP9, `avc1` H.264, `hvc1` HEVC)
     * and a DASH Audio fMP4 (`mp4a.40.5` HE-AAC, `mp4a.40.2` AAC-LC, `opus`)
     * directly into a universal non-fragmented `.mp4` (`ftyp` + `moov` + `mdat`)
     * with complete `stts`, `ctts`, `stss`, `stsc`, `stsz`, `stco` sample tables.
     */
    private fun isValidMp4ContainerFile(file: File): Boolean {
        if (!file.exists() || file.length() < 2048L) return false
        return runCatching {
            val header = ByteArray(256)
            val bytesRead = FileInputStream(file).use { it.read(header) }
            if (bytesRead < 12) return false

            val utf8Prefix = String(header, 0, minOf(bytesRead, 160), Charsets.UTF_8)
                .trimStart()
                .lowercase(java.util.Locale.ROOT)
            if (utf8Prefix.startsWith("<!doctype") ||
                utf8Prefix.startsWith("<html") ||
                utf8Prefix.startsWith("<head") ||
                utf8Prefix.startsWith("<?xml") ||
                utf8Prefix.startsWith("{")
            ) {
                return false
            }

            val topBox = String(header, 4, 4, Charsets.US_ASCII)
            if (topBox in setOf("ftyp", "moov", "mdat", "styp", "free", "wide", "skip")) {
                return true
            }
            val rawAscii = String(header, 0, minOf(bytesRead, 32), Charsets.US_ASCII)
            rawAscii.contains("ftyp")
        }.getOrDefault(false)
    }

    private fun buildStandardMp4FtypBox(stsdBox: ByteArray?): ByteArray {
        val stsdAscii = stsdBox?.let { String(it, Charsets.US_ASCII) }.orEmpty()
        val brands = mutableListOf("isom", "iso2", "mp41", "avc1")
        if (stsdAscii.contains("av01")) brands.add("av01")
        if (stsdAscii.contains("hvc1") || stsdAscii.contains("hev1")) brands.add("hvc1")

        val out = ByteArrayOutputStream(16 + brands.size * 4)
        out.write("isom".toByteArray(Charsets.US_ASCII))
        writeU32Stream(out, 0x00000200L)
        for (brand in brands) {
            out.write(brand.take(4).toByteArray(Charsets.US_ASCII))
        }
        return makeMp4Box("ftyp", out.toByteArray())
    }

    private fun muxIsoBmffFragmentedMp4(videoFile: File, audioFile: File, outputFile: File): Boolean {
        val v = parseFmp4File(videoFile)
        val a = parseFmp4File(audioFile)

        if (v.ftypBox == null) return false
        val vMvhd = v.mvhdBox ?: return false
        if (v.tkhdBox == null || v.mdhdBox == null || v.hdlrBox == null || v.mediaHeaderBox == null || v.dinfBox == null || v.stsdBox == null) return false
        if (a.tkhdBox == null || a.mdhdBox == null || a.hdlrBox == null || a.mediaHeaderBox == null || a.dinfBox == null || a.stsdBox == null) return false
        if (v.chunks.isEmpty() || a.chunks.isEmpty()) return false

        val standardFtyp = buildStandardMp4FtypBox(v.stsdBox)
        val mvhdScale = when {
            v.mvhdTimescale > 0L -> v.mvhdTimescale
            v.mdhdTimescale > 0L -> v.mdhdTimescale
            else -> 1000L
        }

        val vEffectiveTotalDur = if (v.totalDuration == 0L && v.sampleDurations.isNotEmpty()) {
            maxOf(1L, v.mdhdTimescale / 30L) * v.sampleDurations.size.toLong()
        } else {
            v.totalDuration
        }
        val aEffectiveTotalDur = if (a.totalDuration == 0L && a.sampleDurations.isNotEmpty()) {
            1024L * a.sampleDurations.size.toLong()
        } else {
            a.totalDuration
        }

        val vScaledDur = if (v.mdhdTimescale > 0L) (vEffectiveTotalDur * mvhdScale) / v.mdhdTimescale else vEffectiveTotalDur
        val aScaledDur = if (a.mdhdTimescale > 0L) (aEffectiveTotalDur * mvhdScale) / a.mdhdTimescale else aEffectiveTotalDur
        val mvhdDur = maxOf(vScaledDur, aScaledDur)

        val mvhd = vMvhd.clone()
        val mvhdVer = mvhd[8].toInt() and 0xFF
        if (mvhdVer == 1 && mvhd.size >= 40) {
            writeU64(mvhd, 32, mvhdDur)
        } else if (mvhd.size >= 28) {
            writeU32(mvhd, 24, mvhdDur)
        }
        writeU32(mvhd, mvhd.size - 4, 3L) // next_track_ID = 3

        val dummyVOffsets = LongArray(v.chunks.size)
        val dummyAOffsets = LongArray(a.chunks.size)
        val dummyMoov = makeMp4Box(
            "moov",
            combineMp4Boxes(
                mvhd,
                buildStandardTrakBox(v, 1L, mvhdScale, dummyVOffsets, isVideo = true),
                buildStandardTrakBox(a, 2L, mvhdScale, dummyAOffsets, isVideo = false)
            )
        )

        val mdatDataStart = (standardFtyp.size + dummyMoov.size + 8).toLong()
        val realVOffsets = LongArray(v.chunks.size)
        var curOffset = mdatDataStart
        for (i in v.chunks.indices) {
            realVOffsets[i] = curOffset
            curOffset += v.chunks[i].byteLength.toLong()
        }
        val realAOffsets = LongArray(a.chunks.size)
        for (i in a.chunks.indices) {
            realAOffsets[i] = curOffset
            curOffset += a.chunks[i].byteLength.toLong()
        }

        val finalMoov = makeMp4Box(
            "moov",
            combineMp4Boxes(
                mvhd,
                buildStandardTrakBox(v, 1L, mvhdScale, realVOffsets, isVideo = true),
                buildStandardTrakBox(a, 2L, mvhdScale, realAOffsets, isVideo = false)
            )
        )

        FileOutputStream(outputFile).use { out ->
            out.write(standardFtyp)
            out.write(finalMoov)

            val mdatHeader = ByteArray(8)
            val mdatTotalSize = 8L + v.totalDataBytes + a.totalDataBytes
            writeU32(mdatHeader, 0, mdatTotalSize)
            mdatHeader[4] = 'm'.code.toByte()
            mdatHeader[5] = 'd'.code.toByte()
            mdatHeader[6] = 'a'.code.toByte()
            mdatHeader[7] = 't'.code.toByte()
            out.write(mdatHeader)

            val buf = ByteArray(64 * 1024)
            RandomAccessFile(videoFile, "r").use { vRaf ->
                for (ch in v.chunks) {
                    vRaf.seek(ch.sourceOffset)
                    var rem = ch.byteLength
                    while (rem > 0) {
                        val r = vRaf.read(buf, 0, minOf(buf.size, rem))
                        if (r <= 0) break
                        out.write(buf, 0, r)
                        rem -= r
                    }
                }
            }
            RandomAccessFile(audioFile, "r").use { aRaf ->
                for (ch in a.chunks) {
                    aRaf.seek(ch.sourceOffset)
                    var rem = ch.byteLength
                    while (rem > 0) {
                        val r = aRaf.read(buf, 0, minOf(buf.size, rem))
                        if (r <= 0) break
                        out.write(buf, 0, r)
                        rem -= r
                    }
                }
            }
            out.flush()
        }

        val expectedMinBytes = standardFtyp.size.toLong() + finalMoov.size.toLong() + 8L + v.totalDataBytes + a.totalDataBytes
        return outputFile.exists() && outputFile.length() >= expectedMinBytes && outputFile.length() > 2048L
    }

    private fun parseFmp4File(file: File): ParsedFmp4Track {
        val t = ParsedFmp4Track()
        RandomAccessFile(file, "r").use { raf ->
            val hdr = ByteArray(16)
            val fileLen = raf.length()
            var pos = 0L
            while (pos + 8L <= fileLen) {
                raf.seek(pos)
                if (raf.read(hdr, 0, 8) != 8) break
                var sz = readU32(hdr, 0)
                val type = String(hdr, 4, 4, Charsets.US_ASCII)
                if (sz == 1L) {
                    if (raf.read(hdr, 8, 8) != 8) break
                    sz = readU64(hdr, 8)
                }
                if (sz < 8L || pos + sz > fileLen) break

                when (type) {
                    "ftyp" -> {
                        if (sz <= 4096L) {
                            val b = ByteArray(sz.toInt())
                            raf.seek(pos)
                            raf.readFully(b)
                            t.ftypBox = b
                        }
                    }
                    "moov" -> {
                        if (sz <= 4 * 1024 * 1024L) {
                            val b = ByteArray(sz.toInt())
                            raf.seek(pos)
                            raf.readFully(b)
                            parseMoovBox(b, 8, b.size, t)
                        }
                    }
                    "moof" -> {
                        if (sz <= 2 * 1024 * 1024L) {
                            val b = ByteArray(sz.toInt())
                            raf.seek(pos)
                            raf.readFully(b)
                            parseMoofBox(b, pos, b.size, fileLen, t)
                        }
                    }
                }
                pos += sz
            }
        }
        return t
    }

    private fun parseMoovBox(moov: ByteArray, offset: Int, end: Int, t: ParsedFmp4Track) {
        var pos = offset
        while (pos + 8 <= end) {
            val sz = readU32(moov, pos).toInt()
            val type = String(moov, pos + 4, 4, Charsets.US_ASCII)
            if (sz < 8 || pos + sz > end) break
            val boxEnd = pos + sz
            when (type) {
                "mvhd" -> {
                    t.mvhdBox = moov.copyOfRange(pos, boxEnd)
                    val ver = moov[pos + 8].toInt() and 0xFF
                    t.mvhdTimescale = if (ver == 1 && sz >= 32) readU32(moov, pos + 28) else readU32(moov, pos + 20)
                }
                "tkhd" -> t.tkhdBox = moov.copyOfRange(pos, boxEnd)
                "mdhd" -> {
                    t.mdhdBox = moov.copyOfRange(pos, boxEnd)
                    val ver = moov[pos + 8].toInt() and 0xFF
                    t.mdhdTimescale = if (ver == 1 && sz >= 32) readU32(moov, pos + 28) else readU32(moov, pos + 20)
                }
                "hdlr" -> {
                    if (t.hdlrBox == null && sz >= 20) {
                        val handlerType = String(moov, pos + 16, 4, Charsets.US_ASCII)
                        if (handlerType == "vide" || handlerType == "soun") {
                            t.hdlrBox = moov.copyOfRange(pos, boxEnd)
                        }
                    }
                }
                "vmhd", "smhd" -> t.mediaHeaderBox = moov.copyOfRange(pos, boxEnd)
                "dinf" -> t.dinfBox = moov.copyOfRange(pos, boxEnd)
                "stsd" -> t.stsdBox = moov.copyOfRange(pos, boxEnd)
                "trex" -> {
                    if (sz >= 32) {
                        t.defaultSampleDescIndex = readU32(moov, pos + 16)
                        t.defaultSampleDuration = readU32(moov, pos + 20)
                        t.defaultSampleSize = readU32(moov, pos + 24)
                        t.defaultSampleFlags = readU32(moov, pos + 28)
                    }
                }
                "trak", "mdia", "minf", "stbl", "mvex" -> parseMoovBox(moov, pos + 8, boxEnd, t)
            }
            pos = boxEnd
        }
    }

    private fun parseMoofBox(moof: ByteArray, moofFileOffset: Long, moofSize: Int, fileLen: Long, t: ParsedFmp4Track) {
        var pos = 8
        while (pos + 8 <= moofSize) {
            val sz = readU32(moof, pos).toInt()
            val type = String(moof, pos + 4, 4, Charsets.US_ASCII)
            if (sz < 8 || pos + sz > moofSize) break
            if (type == "traf") {
                var c = pos + 8
                val trafEnd = pos + sz
                var baseDataOffset = moofFileOffset
                var implicitDataOff = moofSize + 8
                var defDur = t.defaultSampleDuration
                var defSize = t.defaultSampleSize
                var defFlags = t.defaultSampleFlags

                while (c + 8 <= trafEnd) {
                    val sSz = readU32(moof, c).toInt()
                    val sType = String(moof, c + 4, 4, Charsets.US_ASCII)
                    if (sSz < 8 || c + sSz > trafEnd) break
                    val flags = ((moof[c + 9].toInt() and 0xFF) shl 16) or
                        ((moof[c + 10].toInt() and 0xFF) shl 8) or
                        (moof[c + 11].toInt() and 0xFF)

                    if (sType == "tfhd") {
                        var p = c + 16
                        if ((flags and 0x01) != 0) { baseDataOffset = readU64(moof, p); p += 8 }
                        if ((flags and 0x02) != 0) { p += 4 }
                        if ((flags and 0x08) != 0) { defDur = readU32(moof, p); p += 4 }
                        if ((flags and 0x10) != 0) { defSize = readU32(moof, p); p += 4 }
                        if ((flags and 0x20) != 0) { defFlags = readU32(moof, p); p += 4 }
                    } else if (sType == "trun") {
                        val sc = readU32(moof, c + 12).toInt()
                        var p = c + 16
                        val hasExplicitDataOffset = (flags and 0x01) != 0
                        val dataOff = if (hasExplicitDataOffset) readI32(moof, p).also { p += 4 } else implicitDataOff
                        var firstFlags = defFlags
                        if ((flags and 0x04) != 0) { firstFlags = readU32(moof, p); p += 4 }

                        val runDurations = ArrayList<Long>(sc)
                        val runSizes = ArrayList<Long>(sc)
                        val runFlags = ArrayList<Long>(sc)
                        val runCts = ArrayList<Int>(sc)
                        var runDurationSum = 0L
                        var chunkBytes = 0

                        for (i in 0 until sc) {
                            val dur = if ((flags and 0x100) != 0) readU32(moof, p).also { p += 4 } else defDur
                            val smpSz = if ((flags and 0x200) != 0) readU32(moof, p).also { p += 4 } else defSize
                            val smpFl = if ((flags and 0x400) != 0) readU32(moof, p).also { p += 4 } else if (i == 0) firstFlags else defFlags
                            val cts = if ((flags and 0x800) != 0) readI32(moof, p).also { p += 4 } else 0

                            runDurations.add(dur)
                            runSizes.add(smpSz)
                            runFlags.add(smpFl)
                            runCts.add(cts)
                            runDurationSum += dur
                            chunkBytes += smpSz.toInt()
                        }

                        val chunkSourceOffset = baseDataOffset + dataOff.toLong()
                        if (sc > 0 && chunkBytes > 0 && chunkSourceOffset >= 0L && chunkSourceOffset + chunkBytes.toLong() <= fileLen) {
                            t.sampleDurations.addAll(runDurations)
                            t.sampleSizes.addAll(runSizes)
                            t.sampleFlags.addAll(runFlags)
                            t.sampleCtsOffsets.addAll(runCts)
                            t.totalDuration += runDurationSum
                            t.chunks.add(
                                Fmp4ChunkRun(
                                    sourceOffset = chunkSourceOffset,
                                    byteLength = chunkBytes,
                                    sampleCount = sc
                                )
                            )
                            t.totalDataBytes += chunkBytes.toLong()
                        }
                        implicitDataOff = if (hasExplicitDataOffset) dataOff + chunkBytes else implicitDataOff + chunkBytes
                    }
                    c += sSz
                }
            }
            pos += sz
        }
    }

    private fun buildStandardTrakBox(
        t: ParsedFmp4Track,
        trackId: Long,
        mvhdTimescale: Long,
        chunkOffsets: LongArray,
        isVideo: Boolean
    ): ByteArray {
        val (effectiveDurations, effectiveTotalDur) = if (t.totalDuration == 0L && t.sampleDurations.isNotEmpty()) {
            val fallbackPerSample = if (isVideo) maxOf(1L, t.mdhdTimescale / 30L) else 1024L
            List(t.sampleDurations.size) { fallbackPerSample } to (fallbackPerSample * t.sampleDurations.size.toLong())
        } else {
            t.sampleDurations to t.totalDuration
        }

        val tkhd = t.tkhdBox!!.clone()
        val tkhdVer = tkhd[8].toInt() and 0xFF
        tkhd[9] = 0
        tkhd[10] = 0
        tkhd[11] = 3 // track_enabled | track_in_movie
        val scaledDur = if (t.mdhdTimescale > 0L) (effectiveTotalDur * mvhdTimescale) / t.mdhdTimescale else effectiveTotalDur
        if (tkhdVer == 1 && tkhd.size >= 44) {
            writeU32(tkhd, 28, trackId)
            writeU64(tkhd, 36, scaledDur)
        } else if (tkhd.size >= 32) {
            writeU32(tkhd, 20, trackId)
            writeU32(tkhd, 28, scaledDur)
        }

        val mdhd = t.mdhdBox!!.clone()
        val mdhdVer = mdhd[8].toInt() and 0xFF
        if (mdhdVer == 1 && mdhd.size >= 40) {
            writeU64(mdhd, 32, effectiveTotalDur)
        } else if (mdhd.size >= 28) {
            writeU32(mdhd, 24, effectiveTotalDur)
        }

        val stts = buildSttsBox(effectiveDurations)
        val ctts = buildCttsBox(t.sampleCtsOffsets)
        val stss = if (isVideo) buildStssBox(t.sampleFlags) else ByteArray(0)
        val stsc = buildStscBox(t.chunks)
        val stsz = buildStszBox(t.sampleSizes)
        val stco = buildStcoBox(chunkOffsets)

        val stbl = makeMp4Box("stbl", combineMp4Boxes(t.stsdBox!!, stts, ctts, stss, stsc, stsz, stco))
        val minf = makeMp4Box("minf", combineMp4Boxes(t.mediaHeaderBox!!, t.dinfBox!!, stbl))
        val mdia = makeMp4Box("mdia", combineMp4Boxes(mdhd, t.hdlrBox!!, minf))
        return makeMp4Box("trak", combineMp4Boxes(tkhd, mdia))
    }

    private fun buildSttsBox(durations: List<Long>): ByteArray {
        val counts = ArrayList<Long>()
        val deltas = ArrayList<Long>()
        for (d in durations) {
            if (deltas.isNotEmpty() && deltas[deltas.size - 1] == d) {
                counts[counts.size - 1] = counts[counts.size - 1] + 1L
            } else {
                counts.add(1L)
                deltas.add(d)
            }
        }
        val out = ByteArrayOutputStream(16 + counts.size * 8)
        writeU32Stream(out, 0L)
        writeU32Stream(out, counts.size.toLong())
        for (i in counts.indices) {
            writeU32Stream(out, counts[i])
            writeU32Stream(out, deltas[i])
        }
        return makeMp4Box("stts", out.toByteArray())
    }

    private fun buildCttsBox(offsets: List<Int>): ByteArray {
        var hasNonZero = false
        var hasNegative = false
        for (o in offsets) {
            if (o != 0) hasNonZero = true
            if (o < 0) hasNegative = true
        }
        if (!hasNonZero) return ByteArray(0)
        val counts = ArrayList<Long>()
        val vals = ArrayList<Int>()
        for (o in offsets) {
            if (vals.isNotEmpty() && vals[vals.size - 1] == o) {
                counts[counts.size - 1] = counts[counts.size - 1] + 1L
            } else {
                counts.add(1L)
                vals.add(o)
            }
        }
        val out = ByteArrayOutputStream(16 + counts.size * 8)
        writeU32Stream(out, if (hasNegative) 0x01000000L else 0L)
        writeU32Stream(out, counts.size.toLong())
        for (i in counts.indices) {
            writeU32Stream(out, counts[i])
            writeU32Stream(out, vals[i].toLong() and 0xFFFFFFFFL)
        }
        return makeMp4Box("ctts", out.toByteArray())
    }

    private fun buildStssBox(flags: List<Long>): ByteArray {
        val syncs = ArrayList<Long>()
        for (i in flags.indices) {
            if ((flags[i] and 0x00010000L) == 0L) {
                syncs.add((i + 1).toLong())
            }
        }
        if (syncs.isEmpty() || syncs.size == flags.size) return ByteArray(0)
        val out = ByteArrayOutputStream(16 + syncs.size * 4)
        writeU32Stream(out, 0L)
        writeU32Stream(out, syncs.size.toLong())
        for (s in syncs) writeU32Stream(out, s)
        return makeMp4Box("stss", out.toByteArray())
    }

    private fun buildStscBox(chunks: List<Fmp4ChunkRun>): ByteArray {
        val out = ByteArrayOutputStream(16 + chunks.size * 12)
        writeU32Stream(out, 0L)
        writeU32Stream(out, chunks.size.toLong())
        for (i in chunks.indices) {
            writeU32Stream(out, (i + 1).toLong())
            writeU32Stream(out, chunks[i].sampleCount.toLong())
            writeU32Stream(out, 1L)
        }
        return makeMp4Box("stsc", out.toByteArray())
    }

    private fun buildStszBox(sizes: List<Long>): ByteArray {
        val out = ByteArrayOutputStream(20 + sizes.size * 4)
        writeU32Stream(out, 0L)
        writeU32Stream(out, 0L)
        writeU32Stream(out, sizes.size.toLong())
        for (s in sizes) writeU32Stream(out, s)
        return makeMp4Box("stsz", out.toByteArray())
    }

    private fun buildStcoBox(chunkOffsets: LongArray): ByteArray {
        val out = ByteArrayOutputStream(16 + chunkOffsets.size * 4)
        writeU32Stream(out, 0L)
        writeU32Stream(out, chunkOffsets.size.toLong())
        for (o in chunkOffsets) writeU32Stream(out, o)
        return makeMp4Box("stco", out.toByteArray())
    }

    private fun makeMp4Box(type: String, payload: ByteArray): ByteArray {
        val res = ByteArray(8 + payload.size)
        writeU32(res, 0, res.size.toLong())
        val t = type.toByteArray(Charsets.US_ASCII)
        System.arraycopy(t, 0, res, 4, 4)
        System.arraycopy(payload, 0, res, 8, payload.size)
        return res
    }

    private fun combineMp4Boxes(vararg boxes: ByteArray): ByteArray {
        var total = 0
        for (b in boxes) total += b.size
        val res = ByteArray(total)
        var pos = 0
        for (b in boxes) {
            if (b.isNotEmpty()) {
                System.arraycopy(b, 0, res, pos, b.size)
                pos += b.size
            }
        }
        return res
    }

    private fun readU32(b: ByteArray, o: Int): Long {
        return ((b[o].toLong() and 0xFFL) shl 24) or
            ((b[o + 1].toLong() and 0xFFL) shl 16) or
            ((b[o + 2].toLong() and 0xFFL) shl 8) or
            (b[o + 3].toLong() and 0xFFL)
    }

    private fun readI32(b: ByteArray, o: Int): Int = readU32(b, o).toInt()

    private fun readU64(b: ByteArray, o: Int): Long {
        return (readU32(b, o) shl 32) or (readU32(b, o + 4) and 0xFFFFFFFFL)
    }

    private fun writeU32(b: ByteArray, o: Int, v: Long) {
        b[o] = ((v ushr 24) and 0xFFL).toByte()
        b[o + 1] = ((v ushr 16) and 0xFFL).toByte()
        b[o + 2] = ((v ushr 8) and 0xFFL).toByte()
        b[o + 3] = (v and 0xFFL).toByte()
    }

    private fun writeU64(b: ByteArray, o: Int, v: Long) {
        writeU32(b, o, v ushr 32)
        writeU32(b, o + 4, v and 0xFFFFFFFFL)
    }

    private fun writeU32Stream(out: ByteArrayOutputStream, v: Long) {
        out.write(((v ushr 24) and 0xFFL).toInt())
        out.write(((v ushr 16) and 0xFFL).toInt())
        out.write(((v ushr 8) and 0xFFL).toInt())
        out.write((v and 0xFFL).toInt())
    }
}
