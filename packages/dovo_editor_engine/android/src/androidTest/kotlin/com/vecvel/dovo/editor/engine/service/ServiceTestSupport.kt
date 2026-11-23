// OWNER: AND-12
//
// Test support of the AND-12 instrumented tests: grants POST_NOTIFICATIONS to the test app (API 33+)
// so the export notifications can be inspected, an activity in the test app (androidx.test's
// EmptyActivity through AND-14's FragmentRequests relay; the library test APK declares no activity of
// its own) so the app is in the foreground when an export starts and has a task in Recents, an
// engine harness per test (AND-11's ExportHarness: own roots, production coordinator) registered
// with ExportService, the "Flutter engine goes away with the activity" rule (the sink detaches when
// the activity is destroyed, as the plugin's FlutterActivity engine does), plan builders over ENG-05's
// frame_counter_1080p30.mp4 fixture, MediaStore / notification / service readers, and [EncoderGate]:
// a video-encoder wrapper installed through the coordinator's test-only encoderFactoryDecorator that
// holds an export at a known point (after N encoded frames) until the test opens it, so a step that
// must happen mid-export (Cancel, onTimeout, the activity going away, a detach) cannot race the
// export's completion under load. While held it lets one encoded frame through per second (the
// muxer's no-sample watchdog is 10 s or more) so the export stays alive but cannot finish within a
// test step; the production path is unchanged (the decorator is null outside tests).

package com.vecvel.dovo.editor.engine.service

import android.Manifest
import android.app.Activity
import android.app.Application
import android.app.NotificationManager
import android.content.ContentUris
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.media.MediaCodec
import android.media.metrics.LogSessionId
import android.provider.MediaStore
import android.service.notification.StatusBarNotification
import android.util.Log
import androidx.media3.common.Format
import androidx.media3.decoder.DecoderInputBuffer
import androidx.media3.transformer.Codec
import androidx.test.platform.app.InstrumentationRegistry
import com.vecvel.dovo.editor.engine.export.ExportHarness
import com.vecvel.dovo.editor.engine.export.ExportNotification
import com.vecvel.dovo.editor.engine.export.ExportPlans
import com.vecvel.dovo.editor.engine.export.ExportService
import com.vecvel.dovo.editor.engine.pigeon.EngineEventKindMsg
import com.vecvel.dovo.editor.engine.plan.FrameGrid
import com.vecvel.dovo.editor.engine.plan.PlanAsset
import com.vecvel.dovo.editor.engine.plan.PlanAssetKind
import com.vecvel.dovo.editor.engine.plan.PlanCanvas
import com.vecvel.dovo.editor.engine.plan.PlanSize
import com.vecvel.dovo.editor.engine.plan.PlanTarget
import com.vecvel.dovo.editor.engine.plan.RenderPlan
import android.view.Surface
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

const val SERVICE_TEST_TAG = "DovoServiceTest"

object ServiceTest {
    val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    val app get() = instrumentation.targetContext.applicationContext

    /** Grants POST_NOTIFICATIONS (API 33+) so notifications are posted and readable. */
    fun grantNotifications() {
        if (Build.VERSION.SDK_INT >= 33) instrumentation.uiAutomation.grantRuntimePermission(app.packageName, Manifest.permission.POST_NOTIFICATIONS)
    }

    /** Runs [block] on main and returns its value. */
    fun <T> onMain(block: () -> T): T {
        var out: Result<T>? = null
        instrumentation.runOnMainSync { out = runCatching(block) }
        return out!!.getOrThrow()
    }

    /** Polls [condition] every 50 ms until true or [timeoutMs]; returns the final value. */
    fun waitFor(timeoutMs: Long, condition: () -> Boolean): Boolean {
        val end = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < end) {
            if (condition()) return true
            Thread.sleep(50)
        }
        return condition()
    }

    /** The running service, or null. */
    fun service(): ExportService? = ExportService.current()

    /** Waits until the service is in the foreground. */
    fun awaitForeground(timeoutMs: Long = 15_000): ExportService {
        check(waitFor(timeoutMs) { service()?.isForeground == true }) { "ExportService did not enter the foreground" }
        return service()!!
    }

    /** Waits until the service has stopped. */
    fun awaitStopped(timeoutMs: Long = 15_000): Boolean = waitFor(timeoutMs) { service() == null }

    /** Our app's posted notification [id], or null. */
    fun notification(id: Int): StatusBarNotification? =
        app.getSystemService(NotificationManager::class.java).activeNotifications.firstOrNull { it.id == id }

    fun foregroundNotification(): StatusBarNotification? = notification(ExportNotification.FOREGROUND_ID)

    /** `dumpsys activity services <pkg>` of the test app (evidence of the FGS state and type). */
    fun dumpServices(): String = shell("dumpsys activity services ${app.packageName}")

    fun shell(command: String): String {
        val pfd = instrumentation.uiAutomation.executeShellCommand(command)
        val out = ByteArrayOutputStream()
        android.os.ParcelFileDescriptor.AutoCloseInputStream(pfd).use { it.copyTo(out) }
        return out.toString("UTF-8")
    }

    /** Installed packages (shell: package visibility hides them from the test app). */
    fun installed(pkg: String): Boolean = shell("pm list packages $pkg").lines().any { it.trim() == "package:$pkg" }

    /** The uid of [pkg] (shell `pm list packages -U`). */
    fun uidOf(pkg: String): Int {
        val line = shell("pm list packages -U $pkg").lines().firstOrNull { it.trim().startsWith("package:$pkg ") }
            ?: error("$pkg not installed")
        return Regex("""uid:(\d+)""").find(line)!!.groupValues[1].toInt()
    }

    /** Packages with an activity for ACTION_SEND of [mime] (shell query; package visibility). */
    fun sendTargets(mime: String): List<String> =
        shell("cmd package query-activities --brief -a android.intent.action.SEND -t $mime").lines()
            .mapNotNull { Regex("""^\s*([A-Za-z0-9_.]+)/""").find(it)?.groupValues?.get(1) }
            .distinct()
            .filter { it != app.packageName }

    /**
     * frame_counter_1080p30 at [w]x[h] for [frames] output frames at [fps] (no audio), shown at its
     * own speed (at most its 8 s): a long enough export for the service tests.
     */
    fun counterPlan(frames: Long, w: Int = 1280, h: Int = 720, fps: Int = 30): RenderPlan {
        val g = FrameGrid.of(fps)
        return RenderPlan(
            rev = 1, target = PlanTarget.EXPORT, canvas = PlanCanvas(w, h, fps), durUs = g.timeOfFrame(frames),
            assets = mapOf("md_src" to PlanAsset(PlanAssetKind.VIDEO, ExportPlans.media("frame_counter_1080p30.mp4"), fp = "fc1080", w = 1920, h = 1080, durUs = 8_000_000)),
            layers = listOf(ExportPlans.mediaLayer("it_v#v", 10, 0, g, 0, frames, 0, 30, base = PlanSize(w.toDouble(), h.toDouble()))),
            audio = emptyList(),
        )
    }

    /** Whether [h] received a terminal event for [jobId]. */
    fun ended(h: ExportHarness, jobId: String): Boolean =
        h.events.any { it.jobId == jobId && (it.kind == EngineEventKindMsg.JOB_DONE || it.kind == EngineEventKindMsg.FAILURE) }

    /** A MediaStore row of our gallery insert. */
    data class GalleryRow(val id: Long, val name: String, val relativePath: String?, val pending: Int, val size: Long, val mime: String?)

    fun galleryRow(uri: Uri): GalleryRow? {
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.RELATIVE_PATH,
            MediaStore.MediaColumns.IS_PENDING,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.MIME_TYPE,
        )
        app.contentResolver.query(uri, projection, null, null, null)?.use { c ->
            if (!c.moveToFirst()) return null
            return GalleryRow(c.getLong(0), c.getString(1), c.getString(2), c.getInt(3), c.getLong(4), c.getString(5))
        }
        return null
    }

    /** Our rows under Movies/Dovo on the primary volume (a collection query, as a gallery does). */
    fun galleryIds(): List<Long> {
        val collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val out = ArrayList<Long>()
        app.contentResolver.query(
            collection, arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?", arrayOf("Movies/Dovo%"), null,
        )?.use { c -> while (c.moveToNext()) out += c.getLong(0) }
        return out
    }

    fun galleryUri(id: Long): Uri = ContentUris.withAppendedId(MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), id)

    fun deleteGallery(uri: Uri) {
        try {
            app.contentResolver.delete(uri, null, null)
        } catch (e: RuntimeException) {
            Log.w(SERVICE_TEST_TAG, "gallery cleanup failed: $e")
        }
    }
}

/**
 * Detaches [h]'s event sink when an activity of this app is destroyed, as the plugin's Flutter
 * engine does when FlutterActivity goes away (no Dart listener → detached completion, D-39).
 */
class DetachOnDestroy(private val h: ExportHarness) : Application.ActivityLifecycleCallbacks {
    val destroyed = CountDownLatch(1)

    fun install() = ServiceTest.onMain { (ServiceTest.app as Application).registerActivityLifecycleCallbacks(this) }

    fun uninstall() = ServiceTest.onMain { (ServiceTest.app as Application).unregisterActivityLifecycleCallbacks(this) }

    fun awaitDestroyed(timeoutMs: Long): Boolean = destroyed.await(timeoutMs, TimeUnit.MILLISECONDS)

    override fun onActivityDestroyed(activity: Activity) {
        // ExportHarness.detach uses runOnMainSync, which must not run on main.
        Thread {
            h.detach()
            destroyed.countDown()
        }.start()
    }

    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}

    override fun onActivityStarted(activity: Activity) {}

    override fun onActivityResumed(activity: Activity) {}

    override fun onActivityPaused(activity: Activity) {}

    override fun onActivityStopped(activity: Activity) {}

    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
}

/**
 * Holds an export's video encoder output after [holdAfter] encoded frames until [open] (file header).
 * [install] it on a harness before `start`; every video encoder of the job (the portrait retry
 * included) shares the gate. While held, one frame passes per [trickleMs] so the muxer watchdog
 * does not fire; a 240-frame job held at frame 30 needs more than 200 s to finish.
 */
class EncoderGate(private val holdAfter: Int = 30, private val trickleMs: Long = 1_000) {
    private val held = CountDownLatch(1)

    @Volatile private var opened = false

    @Volatile var passed = 0
        private set

    /** Frames that passed while the gate held the encoder (the trickle). */
    @Volatile var passedWhileHeld = 0
        private set

    fun install(h: ExportHarness) {
        h.coordinator.encoderFactoryDecorator = { base -> Factory(base) }
    }

    /** True once the encoder is held (holdAfter frames passed and a further frame was refused). */
    fun awaitHeld(timeoutMs: Long = 120_000): Boolean = held.await(timeoutMs, TimeUnit.MILLISECONDS)

    val isHeld: Boolean get() = held.count == 0L && !opened

    /** Lets the export run to its end at full speed. */
    fun open() {
        opened = true
    }

    private inner class Factory(private val base: Codec.EncoderFactory) : Codec.EncoderFactory {
        override fun createForAudioEncoding(format: Format, logSessionId: LogSessionId?): Codec = base.createForAudioEncoding(format, logSessionId)

        override fun createForVideoEncoding(format: Format, logSessionId: LogSessionId?): Codec = Gated(base.createForVideoEncoding(format, logSessionId))

        override fun isVideoFormatSupported(format: Format): Boolean = base.isVideoFormatSupported(format)

        override fun audioNeedsEncoding(): Boolean = base.audioNeedsEncoding()

        override fun videoNeedsEncoding(): Boolean = base.videoNeedsEncoding()
    }

    /** Called on Transformer's internal thread only. */
    private inner class Gated(private val c: Codec) : Codec {
        /** The current output buffer was let through and is not released yet. */
        private var passing = false

        /** [passing] is a trickle slot of the held gate. */
        private var trickle = false
        private var lastPassMs = 0L

        private fun mayPass(): Boolean {
            if (passing) return true
            if (opened || passed < holdAfter) {
                passing = true
                return true
            }
            held.countDown()
            val now = System.currentTimeMillis()
            if (now - lastPassMs >= trickleMs) {
                passing = true
                trickle = true
                return true
            }
            return false
        }

        private fun released() {
            if (!passing) return
            passing = false
            passed++
            if (trickle) passedWhileHeld++
            trickle = false
            lastPassMs = System.currentTimeMillis()
        }

        override fun getOutputBuffer(): ByteBuffer? = if (mayPass()) c.getOutputBuffer() else null

        override fun getOutputBufferInfo(): MediaCodec.BufferInfo? = if (passing) c.getOutputBufferInfo() else null

        override fun releaseOutputBuffer(render: Boolean) {
            c.releaseOutputBuffer(render)
            released()
        }

        override fun releaseOutputBuffer(renderPresentationTimeUs: Long) {
            c.releaseOutputBuffer(renderPresentationTimeUs)
            released()
        }

        override fun getConfigurationFormat(): Format = c.configurationFormat

        override fun getName(): String = c.name

        override fun getInputSurface(): Surface = c.inputSurface

        override fun getMaxPendingFrameCount(): Int = c.maxPendingFrameCount

        override fun maybeDequeueInputBuffer(inputBuffer: DecoderInputBuffer): Boolean = c.maybeDequeueInputBuffer(inputBuffer)

        override fun queueInputBuffer(inputBuffer: DecoderInputBuffer) = c.queueInputBuffer(inputBuffer)

        override fun signalEndOfInputStream() = c.signalEndOfInputStream()

        override fun getInputFormat(): Format = c.inputFormat

        override fun getOutputFormat(): Format? = c.outputFormat

        override fun isEnded(): Boolean = c.isEnded

        override fun release() = c.release()
    }
}
