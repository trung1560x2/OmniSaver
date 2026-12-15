package com.omnisaver.videodownloader.util

import android.content.Context
import android.net.Uri
import android.util.Base64
import com.omnisaver.videodownloader.model.MediaOption
import com.omnisaver.videodownloader.model.MediaType
import com.omnisaver.videodownloader.model.SocialPlatform
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLDecoder
import java.security.MessageDigest
import java.util.Locale

/**
 * Tracks stable fingerprints of downloaded Stories, Videos, Audio, and Photos
 * so re-opening the same Story bucket marks seen items as `ĐÃ TẢI ✓` and skips duplicates.
 */
class DownloadedLedgerStore(context: Context) {

    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val keyOrder = ArrayList<String>()
    private val keySet = HashSet<String>()

    init {
        loadFromPrefs()
    }

    @Synchronized
    private fun loadFromPrefs() {
        keyOrder.clear()
        keySet.clear()
        val raw = prefs.getString(KEY_LEDGER, null) ?: return
        runCatching {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val k = arr.optString(i).trim()
                if (k.isNotEmpty() && keySet.add(k)) {
                    keyOrder.add(k)
                }
            }
        }
    }

    @Synchronized
    private fun persist() {
        val arr = JSONArray()
        for (k in keyOrder) {
            arr.put(k)
        }
        prefs.edit().putString(KEY_LEDGER, arr.toString()).apply()
    }

    @Synchronized
    fun markDownloaded(url: String, platform: SocialPlatform, mediaType: MediaType) {
        val key = computeStreamKey(url, platform, mediaType)
        if (key.isEmpty()) return
        if (keySet.contains(key)) {
            keyOrder.remove(key)
            keyOrder.add(key)
        } else {
            keySet.add(key)
            keyOrder.add(key)
            while (keyOrder.size > MAX_ENTRIES) {
                val oldest = keyOrder.removeAt(0)
                keySet.remove(oldest)
            }
        }
        persist()
    }

    @Synchronized
    fun isDownloaded(option: MediaOption, platform: SocialPlatform): Boolean {
        val key = computeStreamKey(option.url, platform, option.mediaType)
        return key.isNotEmpty() && keySet.contains(key)
    }

    @Synchronized
    fun isDownloaded(url: String, platform: SocialPlatform, mediaType: MediaType): Boolean {
        val key = computeStreamKey(url, platform, mediaType)
        return key.isNotEmpty() && keySet.contains(key)
    }

    @Synchronized
    fun countDownloaded(options: List<MediaOption>, platform: SocialPlatform): Int {
        return options.count { isDownloaded(it, platform) }
    }

    @Synchronized
    fun clear() {
        keyOrder.clear()
        keySet.clear()
        prefs.edit().remove(KEY_LEDGER).apply()
    }

    companion object {
        private const val PREFS_NAME = "omnisaver_downloaded_ledger_v1"
        private const val KEY_LEDGER = "stream_keys_json"
        private const val MAX_ENTRIES = 2000

        fun computeStreamKey(url: String, platform: SocialPlatform, mediaType: MediaType): String {
            val cleaned = url.replace("&amp;", "&").trim()
            if (cleaned.isEmpty()) return ""

            // 1. Facebook / Instagram `efg=` embedded JSON `video_id`
            val efgMatch = Regex("""[?&]efg=([^&"'\s]+)""").find(cleaned)?.groupValues?.getOrNull(1)
            if (!efgMatch.isNullOrBlank()) {
                val urlDecoded = runCatching { URLDecoder.decode(efgMatch, "UTF-8") }.getOrDefault(efgMatch)
                val vid = runCatching {
                    val bytes = try {
                        Base64.decode(urlDecoded, Base64.URL_SAFE or Base64.NO_WRAP)
                    } catch (_: Exception) {
                        Base64.decode(urlDecoded, Base64.DEFAULT)
                    }
                    val json = JSONObject(String(bytes, Charsets.UTF_8))
                    json.optString("video_id", "").trim()
                        .takeIf { it.isNotEmpty() && it != "0" && it.all(Char::isDigit) }
                }.getOrNull()
                if (!vid.isNullOrBlank()) {
                    return "${platform.name}_efg_${vid}_${mediaType.name}"
                }
            }

            // 2. Normalized host + last 2 path segments without ephemeral CDN tokens
            val noQuery = cleaned.substringBefore('?').substringBefore('#')
            val parsed = runCatching { Uri.parse(noQuery) }.getOrNull()
            val host = parsed?.host?.lowercase(Locale.ROOT).orEmpty()
            val segments = parsed?.pathSegments?.filter { it.isNotBlank() }.orEmpty()
            val tail = segments.takeLast(2).joinToString("/").lowercase(Locale.ROOT)
            val rawPathKey = if (host.isNotEmpty() && tail.isNotEmpty()) {
                "$host/$tail"
            } else {
                noQuery.lowercase(Locale.ROOT)
            }
            val compactKey = if (rawPathKey.length > 96) {
                sha256Hex(rawPathKey).take(24)
            } else {
                rawPathKey
            }
            return "${platform.name}_path_${compactKey}_${mediaType.name}"
        }

        private fun sha256Hex(input: String): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
