package com.vecvel.dovo_downloads

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class DovoDownloadsPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    private lateinit var context: Context
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newCachedThreadPool()
    private val activeTasks = ConcurrentHashMap<String, DownloadTask>()
    private val externalActivities = ConcurrentHashMap<String, String>()
    private val pendingTerminalEvents = ArrayList<Map<String, Any>>()

    private class DownloadTask(val id: String, val title: String) {
        val cancelled = AtomicBoolean(false)
        @Volatile var connection: HttpURLConnection? = null
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        val methods = MethodChannel(binding.binaryMessenger, "dovo_downloads/methods")
        methods.setMethodCallHandler(this)
        methodChannel = methods

        val events = EventChannel(binding.binaryMessenger, "dovo_downloads/events")
        events.setStreamHandler(this)
        eventChannel = events

        DownloadForegroundService.onCancelFromNotification = { id ->
            cancelTask(id)
            emit(mapOf("type" to "action", "action" to "cancel", "id" to id))
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        DownloadForegroundService.onCancelFromNotification = null
        executor.shutdownNow()
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        synchronized(pendingTerminalEvents) {
            for (ev in pendingTerminalEvents) {
                events?.success(ev)
            }
            pendingTerminalEvents.clear()
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "head" -> {
                val urlStr = call.argument<String>("url")
                if (urlStr == null) {
                    result.success(mapOf("status" to 0, "size" to -1, "mime" to ""))
                    return
                }
                executor.execute {
                    val answer = performHead(urlStr)
                    mainHandler.post { result.success(answer) }
                }
            }
            "networkCost" -> result.success(networkSnapshot())
            "start" -> {
                val id = call.argument<String>("id")
                val urlStr = call.argument<String>("url")
                val dest = call.argument<String>("destination")
                val title = call.argument<String>("title")
                if (id.isNullOrEmpty() || urlStr.isNullOrEmpty() || dest.isNullOrEmpty()) {
                    result.error("badArguments", "start requires id, url, and destination", null)
                    return
                }
                startDownload(id, urlStr, dest, title ?: File(dest).name)
                result.success(null)
            }
            "cancel" -> {
                val id = call.argument<String>("id")
                if (id == null) {
                    result.error("badArguments", "cancel requires id", null)
                    return
                }
                cancelTask(id)
                result.success(null)
            }
            "active" -> result.success(activeTasks.keys().toList())
            "beginActivity" -> {
                val id = call.argument<String>("id") ?: return result.success(null)
                val title = call.argument<String>("title") ?: "Download"
                val total = call.argument<Number>("total")?.toLong() ?: -1L
                externalActivities[id] = title
                DownloadForegroundService.updateProgress(context, id, title, 0L, total)
                result.success(null)
            }
            "updateActivity" -> {
                val id = call.argument<String>("id") ?: return result.success(null)
                val title = call.argument<String>("title") ?: externalActivities[id] ?: "Download"
                val received = call.argument<Number>("received")?.toLong() ?: 0L
                val total = call.argument<Number>("total")?.toLong() ?: -1L
                externalActivities[id] = title
                DownloadForegroundService.updateProgress(context, id, title, received, total)
                result.success(null)
            }
            "endActivity" -> {
                val id = call.argument<String>("id") ?: return result.success(null)
                val title = call.argument<String>("title") ?: externalActivities.remove(id) ?: "Download"
                val completed = call.argument<Boolean>("completed") == true
                externalActivities.remove(id)
                DownloadForegroundService.finish(
                    context,
                    id,
                    title,
                    completed = completed,
                    stopForeground = activeTasks.isEmpty() && externalActivities.isEmpty(),
                )
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun performHead(urlStr: String): Map<String, Any> {
        var conn: HttpURLConnection? = null
        return try {
            val url = URL(urlStr)
            conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "HEAD"
                connectTimeout = 10_000
                readTimeout = 10_000
                instanceFollowRedirects = true
            }
            val status = conn.responseCode
            val len = conn.contentLengthLong
            val mime = conn.contentType?.substringBefore(';')?.trim() ?: ""
            mapOf("status" to status, "size" to len, "mime" to mime)
        } catch (_: Exception) {
            mapOf("status" to 0, "size" to -1L, "mime" to "")
        } finally {
            conn?.disconnect()
        }
    }

    private fun networkSnapshot(): Map<String, Any> {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val net = cm.activeNetwork
        val caps = if (net != null) cm.getNetworkCapabilities(net) else null
        val reachable = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
        val unmetered = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true
        return mapOf(
            "reachable" to reachable,
            "expensive" to (reachable && !unmetered),
            "constrained" to false,
        )
    }

    private fun startDownload(id: String, urlStr: String, destPath: String, title: String) {
        if (activeTasks.containsKey(id)) return
        val task = DownloadTask(id, title)
        activeTasks[id] = task
        DownloadForegroundService.updateProgress(context, id, title, 0L, -1L)

        executor.execute {
            val destFile = File(destPath)
            val partFile = File("$destPath.part")
            destFile.parentFile?.mkdirs()
            try {
                val url = URL(urlStr)
                val conn = (url.openConnection() as HttpURLConnection).apply {
                    connectTimeout = 15_000
                    readTimeout = 30_000
                    instanceFollowRedirects = true
                }
                task.connection = conn
                val status = conn.responseCode
                if (status >= 400) {
                    emit(mapOf("type" to "failed", "id" to id, "reason" to "server", "status" to status))
                    finishTask(id, title, completed = false)
                    return@execute
                }
                val total = conn.contentLengthLong
                var received = 0L
                var lastReport = 0L
                val buf = ByteArray(64 * 1024)
                conn.inputStream.use { input ->
                    FileOutputStream(partFile).use { output ->
                        while (!task.cancelled.get()) {
                            val n = input.read(buf)
                            if (n == -1) break
                            output.write(buf, 0, n)
                            received += n
                            val now = System.currentTimeMillis()
                            if (now - lastReport >= 250L || (total > 0 && received >= total)) {
                                lastReport = now
                                emit(mapOf("type" to "progress", "id" to id, "received" to received, "total" to total))
                                DownloadForegroundService.updateProgress(context, id, title, received, total)
                            }
                        }
                    }
                }
                if (task.cancelled.get()) {
                    partFile.delete()
                    emit(mapOf("type" to "cancelled", "id" to id))
                    finishTask(id, title, completed = false)
                    return@execute
                }
                if (destFile.exists()) destFile.delete()
                if (!partFile.renameTo(destFile)) {
                    partFile.copyTo(destFile, overwrite = true)
                    partFile.delete()
                }
                emit(mapOf("type" to "done", "id" to id, "path" to destPath))
                finishTask(id, title, completed = true)
            } catch (_: Exception) {
                partFile.delete()
                if (task.cancelled.get()) {
                    emit(mapOf("type" to "cancelled", "id" to id))
                } else {
                    emit(mapOf("type" to "failed", "id" to id, "reason" to "network", "status" to 0))
                }
                finishTask(id, title, completed = false)
            }
        }
    }

    private fun finishTask(id: String, title: String, completed: Boolean) {
        activeTasks.remove(id)
        DownloadForegroundService.finish(
            context,
            id,
            title,
            completed = completed,
            stopForeground = activeTasks.isEmpty() && externalActivities.isEmpty(),
        )
    }

    private fun cancelTask(id: String) {
        val task = activeTasks[id]
        if (task != null) {
            task.cancelled.set(true)
            task.connection?.disconnect()
        }
        externalActivities.remove(id)
        if (activeTasks.isEmpty() && externalActivities.isEmpty()) {
            DownloadForegroundService.finish(context, id, "", completed = false, stopForeground = true)
        }
    }

    private fun emit(payload: Map<String, Any>) {
        mainHandler.post {
            val sink = eventSink
            if (sink != null) {
                sink.success(payload)
            } else {
                val type = payload["type"] as? String
                if (type == "done" || type == "failed" || type == "cancelled") {
                    synchronized(pendingTerminalEvents) {
                        if (pendingTerminalEvents.size >= 64) pendingTerminalEvents.removeAt(0)
                        pendingTerminalEvents.add(payload)
                    }
                }
            }
        }
    }
}
