package com.vecvel.dovo.platform

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.Executors

class DovoPlatformPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener {

    private lateinit var filesChannel: MethodChannel
    private lateinit var appContext: Context
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingResult: MethodChannel.Result? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        filesChannel = MethodChannel(binding.binaryMessenger, "dovo/platform_files")
        filesChannel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        filesChannel.setMethodCallHandler(null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "openFiles" -> handleOpenFiles(call, result)
            "getSaveLocation", "getDirectoryPath" -> result.success(null)
            else -> result.notImplemented()
        }
    }

    private fun handleOpenFiles(call: MethodCall, result: MethodChannel.Result) {
        val activity = activityBinding?.activity
        if (activity == null) {
            result.success(emptyList<String>())
            return
        }
        if (pendingResult != null) {
            result.error("busy", "Another file picker is already active.", null)
            return
        }

        val multiple = call.argument<Boolean>("multiple") ?: true
        val mimeTypes = call.argument<List<String>>("mimeTypes") ?: emptyList()
        val extensions = call.argument<List<String>>("extensions") ?: emptyList()

        val resolvedMimes = LinkedHashSet<String>()
        resolvedMimes.addAll(mimeTypes.filter { it.isNotBlank() })
        if (resolvedMimes.isEmpty() && extensions.isNotEmpty()) {
            val map = MimeTypeMap.getSingleton()
            for (ext in extensions) {
                val clean = ext.trimStart('.').lowercase()
                val mime = map.getMimeTypeFromExtension(clean)
                if (!mime.isNullOrBlank()) {
                    resolvedMimes.add(mime)
                }
            }
        }

        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, multiple)
            if (resolvedMimes.size == 1) {
                type = resolvedMimes.first()
            } else {
                type = "*/*"
                if (resolvedMimes.isNotEmpty()) {
                    putExtra(Intent.EXTRA_MIME_TYPES, resolvedMimes.toTypedArray())
                }
            }
        }

        pendingResult = result
        activity.startActivityForResult(intent, REQUEST_OPEN_FILES)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_OPEN_FILES) return false
        val result = pendingResult ?: return false
        pendingResult = null

        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(emptyList<String>())
            return true
        }

        val uris = ArrayList<Uri>()
        val clip = data.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i).uri?.let { uris.add(it) }
            }
        } else {
            data.data?.let { uris.add(it) }
        }

        if (uris.isEmpty()) {
            result.success(emptyList<String>())
            return true
        }

        ioExecutor.execute {
            val paths = copyToTempFiles(uris)
            mainHandler.post { result.success(paths) }
        }
        return true
    }

    private fun copyToTempFiles(uris: List<Uri>): List<String> {
        val resolver = appContext.contentResolver
        val staging = File(appContext.cacheDir, "dovo_picked_${UUID.randomUUID()}")
        staging.mkdirs()

        val out = ArrayList<String>(uris.size)
        for ((index, uri) in uris.withIndex()) {
            val name = queryDisplayName(uri) ?: "picked_$index"
            val safeName = name.replace(Regex("[/\\\\]"), "_")
            val dest = File(staging, safeName)
            try {
                resolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(dest).use { output ->
                        input.copyTo(output)
                    }
                }
                if (dest.exists()) {
                    out.add(dest.absolutePath)
                }
            } catch (_: Exception) {
                // Skip unreadable URIs cleanly.
            }
        }
        return out
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            appContext.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (idx >= 0) cursor.getString(idx) else null
                    } else null
                }
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        private const val REQUEST_OPEN_FILES = 0x4450
    }
}
