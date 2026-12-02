package com.vecvel.dovo

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioManager
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.Locale
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    private val channelName = "dovo/media_intent"
    private val playerSystemChannelName = "dovo/player_system"
    private var methodChannel: MethodChannel? = null
    private var playerSystemChannel: MethodChannel? = null
    private var volumeReceiver: BroadcastReceiver? = null
    private var pendingMedia: String? = null

    private fun readMusicVolume(): Double {
        val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return 1.0
        val maxVol = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        if (maxVol <= 0) return 1.0
        val cur = am.getStreamVolume(AudioManager.STREAM_MUSIC)
        return (cur.toDouble() / maxVol.toDouble()).coerceIn(0.0, 1.0)
    }

    private fun writeMusicVolume(normalized: Double) {
        val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        val maxVol = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        if (maxVol <= 0) return
        val target = (normalized.coerceIn(0.0, 1.0) * maxVol).roundToInt().coerceIn(0, maxVol)
        if (am.getStreamVolume(AudioManager.STREAM_MUSIC) != target) {
            am.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
        }
    }

    private fun registerVolumeReceiver() {
        if (volumeReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != "android.media.VOLUME_CHANGED_ACTION") return
                val streamType = intent.getIntExtra("android.media.EXTRA_VOLUME_STREAM_TYPE", -1)
                if (streamType != AudioManager.STREAM_MUSIC) return
                val level = readMusicVolume()
                runOnUiThread {
                    playerSystemChannel?.invokeMethod("systemVolumeChanged", mapOf("value" to level))
                }
            }
        }
        val filter = IntentFilter("android.media.VOLUME_CHANGED_ACTION")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(receiver, filter)
        }
        volumeReceiver = receiver
    }

    private fun unregisterVolumeReceiver() {
        val receiver = volumeReceiver ?: return
        volumeReceiver = null
        try {
            unregisterReceiver(receiver)
        } catch (_: IllegalArgumentException) {
            // Already unregistered.
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        methodChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialMedia" -> {
                    val media = pendingMedia
                    pendingMedia = null
                    result.success(media)
                }
                else -> result.notImplemented()
            }
        }
        val systemChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, playerSystemChannelName)
        playerSystemChannel = systemChannel
        systemChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getSystemVolume" -> {
                        result.success(readMusicVolume())
                    }
                    "setSystemVolume" -> {
                        val value = (call.argument<Number>("value"))?.toDouble()
                        if (value != null) {
                            writeMusicVolume(value)
                        }
                        result.success(null)
                    }
                    "activate" -> {
                        registerVolumeReceiver()
                        result.success(null)
                    }
                    "deactivate" -> {
                        unregisterVolumeReceiver()
                        result.success(null)
                    }
                    "resolveLanguages" -> {
                        val codes = (call.argument<List<String>>("codes") ?: emptyList())
                        val out = HashMap<String, String>()
                        val current = Locale.getDefault()
                        for (raw in codes) {
                            val tag = raw.trim().replace('_', '-')
                            val primary = tag.substringBefore('-').lowercase()
                            if (primary.isEmpty() || primary in setOf("und", "mul", "zxx", "mis")) continue
                            var display = Locale.forLanguageTag(tag).getDisplayName(current).trim()
                            if (display.isEmpty() || display.equals(tag, ignoreCase = true)) {
                                display = Locale(primary).getDisplayLanguage(current).trim()
                            }
                            if (display.isNotEmpty() &&
                                !display.equals(tag, ignoreCase = true) &&
                                !display.equals(primary, ignoreCase = true)
                            ) {
                                out[raw] = display
                            }
                        }
                        result.success(out)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dovo/video_merge")
            .setMethodCallHandler { call, result ->
                if (call.method == "mergeVideos") {
                    val inputs = call.argument<List<String>>("inputs") ?: emptyList()
                    val outputPath = call.argument<String>("outputPath")
                    if (inputs.size < 2 || outputPath.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "Expected >= 2 video inputs", null)
                        return@setMethodCallHandler
                    }
                    Thread {
                        try {
                            mergeVideosAndroid(inputs, outputPath)
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("MERGE_FAILED", e.message ?: "Merge failed", null)
                            }
                        }
                    }.start()
                } else {
                    result.notImplemented()
                }
            }
        pendingMedia?.let {
            channel.invokeMethod("onOpenMedia", it)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        syncIncomingDocumentsAlias()
        handleIntent(intent)
    }

    override fun onDestroy() {
        unregisterVolumeReceiver()
        super.onDestroy()
    }

    // EXTENDED: INT-104/HOM-21A, Windows lane. The document/photo/text share filters live on
    // IncomingDocumentsAlias (AndroidManifest.xml), enabled in the manifest. Earlier development
    // builds could leave it explicitly disabled (component settings survive updates); this hands it
    // back to the manifest. Intents delivered through the alias reach this Activity unchanged (only
    // getComponent() names the alias), so the incoming plugin and handleIntent see them as before.
    private fun syncIncomingDocumentsAlias() {
        try {
            val alias = ComponentName(this, "$packageName.IncomingDocumentsAlias")
            if (packageManager.getComponentEnabledSetting(alias) != PackageManager.COMPONENT_ENABLED_STATE_DEFAULT) {
                packageManager.setComponentEnabledSetting(
                    alias,
                    PackageManager.COMPONENT_ENABLED_STATE_DEFAULT,
                    PackageManager.DONT_KILL_APP,
                )
            }
        } catch (_: Exception) {
            // Never block startup over the share filters.
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent)
    }

    private fun handleIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action == Intent.ACTION_VIEW || action == Intent.ACTION_SEND) {
            val uri: Uri? = intent.data
                ?: (if (intent.clipData != null && intent.clipData!!.itemCount > 0) intent.clipData!!.getItemAt(0).uri else null)
                ?: intent.getParcelableExtra(Intent.EXTRA_STREAM)

            if (uri != null) {
                Thread {
                    val resolved = resolveUri(uri)
                    if (resolved != null) {
                        runOnUiThread {
                            pendingMedia = resolved
                            methodChannel?.invokeMethod("onOpenMedia", resolved)
                        }
                    }
                }.start()
            }
        }
    }

    private fun resolveUri(uri: Uri): String? {
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme == "http" || scheme == "https" || scheme == "rtsp" || scheme == "rtmp") {
            return uri.toString()
        }
        if (scheme == "dovo") {
            val queryUrl = uri.getQueryParameter("url")
            if (!queryUrl.isNullOrEmpty()) return queryUrl
            val ssp = uri.schemeSpecificPart
            if (ssp.startsWith("//")) {
                val target = ssp.substring(2)
                if (target.startsWith("http://") || target.startsWith("https://")) return target
            }
            return uri.toString()
        }
        if (scheme == "file") {
            return uri.path
        }
        if (scheme == "content") {
            return copyContentUriToCache(uri)
        }
        return null
    }

    private fun copyContentUriToCache(uri: Uri): String? {
        return try {
            var fileName = "opened_video"
            try {
                contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (idx != -1) {
                            val name = cursor.getString(idx)
                            if (!name.isNullOrBlank()) {
                                fileName = name
                            }
                        }
                    }
                }
            } catch (_: Exception) {
                uri.lastPathSegment?.let { seg ->
                    val clean = seg.substringAfterLast('/')
                    if (clean.isNotBlank()) fileName = clean
                }
            }

            if (!fileName.contains(".")) {
                val mime = contentResolver.getType(uri)
                val ext = when {
                    mime?.contains("matroska") == true -> ".mkv"
                    mime?.contains("mp4") == true -> ".mp4"
                    mime?.contains("quicktime") == true -> ".mov"
                    mime?.contains("webm") == true -> ".webm"
                    mime?.contains("audio") == true -> ".mp3"
                    mime?.contains("avi") == true -> ".avi"
                    else -> ".mp4"
                }
                fileName += ext
            }

            val safeName = fileName.replace(Regex("[^a-zA-Z0-9._-]"), "_")
            val cacheFolder = File(cacheDir, "open_with").apply { mkdirs() }
            val destFile = File(cacheFolder, safeName)

            contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(destFile).use { output ->
                    input.copyTo(output)
                }
            }
            destFile.absolutePath
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }

    private fun mergeVideosAndroid(inputs: List<String>, outputPath: String) {
        val outFile = File(outputPath)
        outFile.parentFile?.mkdirs()
        if (outFile.exists()) outFile.delete()

        val muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var muxerStarted = false
        var outVideoTrack = -1
        var outAudioTrack = -1
        var timeOffsetUs = 0L
        val buffer = ByteBuffer.allocate(2 * 1024 * 1024)
        val bufferInfo = MediaCodec.BufferInfo()

        try {
            for (input in inputs) {
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(input)
                    var srcVideoTrack = -1
                    var srcAudioTrack = -1
                    for (i in 0 until extractor.trackCount) {
                        val fmt = extractor.getTrackFormat(i)
                        val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                        if (mime.startsWith("video/") && srcVideoTrack == -1) {
                            srcVideoTrack = i
                            if (!muxerStarted) {
                                outVideoTrack = muxer.addTrack(fmt)
                            }
                        } else if (mime.startsWith("audio/") && srcAudioTrack == -1) {
                            srcAudioTrack = i
                            if (!muxerStarted) {
                                outAudioTrack = muxer.addTrack(fmt)
                            }
                        }
                    }
                    if (!muxerStarted) {
                        if (outVideoTrack < 0) {
                            throw IllegalStateException("No video track found in $input")
                        }
                        muxer.start()
                        muxerStarted = true
                    }

                    if (srcVideoTrack >= 0) extractor.selectTrack(srcVideoTrack)
                    if (srcAudioTrack >= 0 && outAudioTrack >= 0) extractor.selectTrack(srcAudioTrack)

                    var maxSampleTimeUs = 0L
                    while (true) {
                        bufferInfo.offset = 0
                        bufferInfo.size = extractor.readSampleData(buffer, 0)
                        if (bufferInfo.size < 0) break

                        val sampleTime = extractor.sampleTime
                        if (sampleTime > maxSampleTimeUs) maxSampleTimeUs = sampleTime
                        bufferInfo.presentationTimeUs = timeOffsetUs + sampleTime
                        bufferInfo.flags = extractor.sampleFlags

                        val track = extractor.sampleTrackIndex
                        val targetTrack = when (track) {
                            srcVideoTrack -> outVideoTrack
                            srcAudioTrack -> outAudioTrack
                            else -> -1
                        }
                        if (targetTrack >= 0) {
                            muxer.writeSampleData(targetTrack, buffer, bufferInfo)
                        }
                        extractor.advance()
                    }
                    timeOffsetUs += maxSampleTimeUs + 33_333L
                } finally {
                    extractor.release()
                }
            }
        } finally {
            if (muxerStarted) {
                try {
                    muxer.stop()
                } catch (_: Exception) {}
            }
            muxer.release()
        }
    }
}
