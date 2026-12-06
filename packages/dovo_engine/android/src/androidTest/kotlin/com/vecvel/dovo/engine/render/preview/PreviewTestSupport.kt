// OWNER: AND-10
//
// Support for the AND-10 instrumented tests (package preview):
// - [FakePreviewSurfaces] / [FakeSurfaceProducer]: the engine's PreviewSurfaces contract over an
//   ImageReader (RGBA_8888), so the tests see every frame the session presents and can drive the
//   reset-in-background lifecycle (onSurfaceCleanup on the main thread, then a new Surface and
//   onSurfaceAvailable), the way Flutter's ImageReaderSurfaceProducer does after a trim.
// - [PreviewHarness]: a PreviewSessionManager on an engine context (AND-06's FreezeEngine roots, the
//   software-first decoder choice the emulator needs) with one opened session, blocking helpers
//   that call the session on dovo-preview, and the captured engine events.
// - [RecordingBackend]: a PreviewBackend that draws on the Surface itself (as AND-16's will) but
//   only records its calls and reports frames at once, for the hand-off and seq tests.
// Plans come from AND-17's PausedPlans (640×360 @ 24 fps over ENG-05's barcode counter).

package com.vecvel.dovo.engine.render.preview

import android.graphics.PixelFormat
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import androidx.test.platform.app.InstrumentationRegistry
import com.vecvel.dovo.engine.render.core.Completion
import com.vecvel.dovo.engine.render.core.EngineContext
import com.vecvel.dovo.engine.render.effects.EffectFixtures
import com.vecvel.dovo.engine.render.freeze.FreezeEngine
import com.vecvel.dovo.engine.render.media.ExactFrames
import com.vecvel.dovo.engine.render.paused.await
import com.vecvel.dovo.engine.render.core.CacheTrimLevel
import com.vecvel.dovo.engine.render.core.PreviewClock
import com.vecvel.dovo.engine.render.core.EngineEventKind
import com.vecvel.dovo.engine.render.core.PlanAck
import com.vecvel.dovo.engine.render.core.PreviewConfig
import com.vecvel.dovo.engine.render.core.PreviewEventKind
import com.vecvel.dovo.engine.render.core.PreviewEvent
import com.vecvel.dovo.engine.render.core.PreviewOpened
import com.vecvel.dovo.engine.render.core.PreviewQuality
import com.vecvel.dovo.engine.render.core.SeekAck
import com.vecvel.dovo.engine.render.plan.PlanTransient
import com.vecvel.dovo.engine.render.plan.PlanWriter
import com.vecvel.dovo.engine.render.plan.RenderPlan
import com.vecvel.dovo.engine.render.plan.RenderPlanPatch
import java.util.Collections
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

const val AND10_TAG = "AND10"

/** One frame the fake producer received: RGBA top-down, its reader generation and arrival time. */
class ProducedFrame(val index: Int, val generation: Int, val width: Int, val height: Int, val rgba: ByteArray, val atNs: Long)

/** A PreviewSurfaceProducer over an ImageReader (file header). */
class FakeSurfaceProducer(private val id: Long) : PreviewSurfaceProducer {
    private val thread = HandlerThread("fake-producer-$id").apply { start() }
    private val handler = Handler(thread.looper)
    private var w = 1
    private var h = 1
    private var reader: ImageReader? = null
    private val oldReaders = ArrayList<ImageReader>()
    @Volatile private var callback: PreviewSurfaceCallback? = null
    private val generation = AtomicInteger()
    private val count = AtomicInteger()

    /** Frames received (the last [KEEP] kept). */
    val frames: MutableList<ProducedFrame> = CopyOnWriteArrayList()

    /** Frames received so far. */
    val frameCount: Int get() = count.get()

    /** Whether [release] was called. */
    @Volatile var released = false
        private set

    /** Reads of [surface] that created a new reader. */
    val generations: Int get() = generation.get()

    override fun id(): Long = id

    override fun release() {
        released = true
        // Close on the reader thread, never under a running read.
        val all = synchronized(this) { (listOfNotNull(reader) + oldReaders).also { reader = null; oldReaders.clear() } }
        handler.post {
            all.forEach { it.close() }
            thread.quitSafely()
        }
    }

    override fun setSize(width: Int, height: Int) {
        w = width
        h = height
    }

    override val width: Int get() = w

    override val height: Int get() = h

    override val surface: Surface
        get() = synchronized(this) {
            val r = reader
            if (r != null && r.width == w && r.height == h) return r.surface
            r?.let { oldReaders += it }
            val next = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 3)
            val gen = generation.incrementAndGet()
            next.setOnImageAvailableListener({ ir -> read(ir, gen) }, handler)
            reader = next
            next.surface
        }

    override fun setCallback(callback: PreviewSurfaceCallback?) {
        this.callback = callback
    }

    private fun read(ir: ImageReader, gen: Int) {
        val image = try {
            ir.acquireLatestImage()
        } catch (_: IllegalStateException) {
            null
        } ?: return
        try {
            readImage(image, gen)
        } catch (_: IllegalStateException) {
            // The reader was closed under us (cleanup / release).
        } finally {
            image.close()
        }
    }

    private fun readImage(image: android.media.Image, gen: Int) {
        image.let {
            val plane = it.planes[0]
            val buf = plane.buffer
            val iw = it.width
            val ih = it.height
            val out = ByteArray(iw * ih * 4)
            for (y in 0 until ih) {
                buf.position(y * plane.rowStride)
                buf.get(out, y * iw * 4, iw * 4)
            }
            frames += ProducedFrame(count.incrementAndGet(), gen, iw, ih, out, System.nanoTime())
            while (frames.size > KEEP) frames.removeAt(0)
        }
    }

    /** Flutter's trim path: onSurfaceCleanup on the main thread, then the reader is closed. Returns the wait in ms. */
    fun simulateCleanup(): Double {
        var ms = 0.0
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val t0 = System.nanoTime()
            callback?.onSurfaceCleanup()
            ms = (System.nanoTime() - t0) / 1e6
            val closing = synchronized(this) { reader.also { reader = null } }
            handler.post { closing?.close() }
        }
        return ms
    }

    /** Flutter's resume path: a new reader, then onSurfaceAvailable on the main thread. */
    fun simulateAvailable() {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            surface
            callback?.onSurfaceAvailable()
        }
    }

    /** The latest frame, or null. */
    fun last(): ProducedFrame? = frames.lastOrNull()

    /** Waits until more than [after] frames arrived; returns the latest. */
    fun awaitFrame(after: Int, timeoutMs: Long = 20_000): ProducedFrame {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            frames.lastOrNull()?.let { if (it.index > after) return it }
            Thread.sleep(5)
        }
        error("no frame after #$after in $timeoutMs ms")
    }

    companion object {
        const val KEEP = 16
    }
}

/** PreviewSurfaces that only make [FakeSurfaceProducer]s. */
class FakePreviewSurfaces : PreviewSurfaces {
    private val ids = AtomicLong(100)

    /** Every producer created. */
    val producers: MutableList<FakeSurfaceProducer> = CopyOnWriteArrayList()

    override fun createSurfaceProducer(): PreviewSurfaceProducer =
        FakeSurfaceProducer(ids.incrementAndGet()).also { producers += it }
}

/** A manager with one opened session over fake preview surfaces (file header). */
class PreviewHarness(
    name: String,
    backend: (() -> PreviewBackend)? = null,
    longSide: Int = 1920,
) : AutoCloseable {
    val engine = FreezeEngine(name)
    val ctx: EngineContext get() = engine.ctx
    val textures = FakePreviewSurfaces()
    val manager = PreviewSessionManager(engine.ctx).apply {
        if (backend != null) backendFactory = backend
        effectAssets = EffectFixtures.assets
        maxPreviewLongSideOverride = longSide
    }
    lateinit var session: PreviewSession
    lateinit var opened: PreviewOpened

    init {
        engine.ctx.sourceFrames.codecSelector = ExactFrames.softwareFirst
    }

    val producer: FakeSurfaceProducer get() = textures.producers.last()

    fun open(quality: PreviewQuality = PreviewQuality.FULL, w: Long = 640, h: Long = 360, fps: Long = 24): PreviewOpened {
        opened = await { cb -> onPreview { manager.open(PreviewConfig(w, h, fps, quality, false), textures, cb) } }
        session = requireNotNull(manager.get(opened.sessionId))
        return opened
    }

    fun onPreview(block: () -> Unit) = ctx.threads.preview.execute(block)

    /** Runs [block] on dovo-preview and waits for it. */
    fun <T> sync(block: () -> T): T = await { cb -> onPreview { cb(runCatching(block)) } }

    fun <T> call(timeoutS: Long = 120, block: (PreviewSession, Completion<T>) -> Unit): T = await(timeoutS) { cb -> onPreview { block(session, cb) } }

    fun setPlan(plan: RenderPlan): PlanAck = call { s, cb -> s.setPlan(PlanWriter.planBytes(plan), cb) }

    fun patch(patch: RenderPlanPatch): PlanAck = call { s, cb -> s.applyPatch(PlanWriter.patchJson(patch).toByteArray(), cb) }

    fun transient(t: PlanTransient) = onPreview { session.setTransient(t.item, PlanWriter.transientJson(t).toByteArray()) }

    fun play(): Long = call { s, cb -> s.play(null, cb) }

    fun pause(): Long = call { s, cb -> s.pause(cb) }

    fun seek(timeUs: Long, exact: Boolean = true): SeekAck = call { s, cb -> s.seek(timeUs, exact, cb) }

    fun capture(): ByteArray = call { s, cb -> s.debugCaptureFrame(cb) }

    fun events(): List<com.vecvel.dovo.engine.render.core.EngineEvent> = synchronized(engine.events) { engine.events.toList() }

    fun previewEvents(kind: PreviewEventKind): List<PreviewEvent> =
        events().filter { it.kind == EngineEventKind.PREVIEW && it.sessionId == opened.sessionId }.mapNotNull { it.previewEvent }.filter { it.kind == kind }

    fun clocks(): List<PreviewClock> = events().filter { it.kind == EngineEventKind.CLOCK && it.sessionId == opened.sessionId }.mapNotNull { it.clock }

    /** Waits until [predicate] holds (polling). */
    fun waitUntil(what: String, timeoutMs: Long = 20_000, predicate: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (predicate()) return
            Thread.sleep(5)
        }
        error("timed out waiting for $what")
    }

    override fun close() {
        try {
            if (this::session.isInitialized) await<Unit> { cb -> onPreview { session.dispose(cb) } }
        } finally {
            try {
                ctx.sourceFrames.trim(CacheTrimLevel.CLEAR_ALL)
            } catch (t: Throwable) {
                Log.w(AND10_TAG, "trim on close failed", t)
            }
            engine.close()
        }
    }
}

/**
 * A backend that draws on the Surface itself, like AND-16's, but only records its calls: frames are
 * "displayed" at once (seek → frameDisplayed(k); play → frameDisplayed(from)). For the hand-off,
 * seq and rebuild tests.
 */
class RecordingBackend : PreviewBackend {
    override val name: String = "recording"
    override val drawsOnSurface: Boolean = true
    lateinit var host: PreviewBackendHost
    val calls: MutableList<String> = Collections.synchronizedList(ArrayList())
    val rebuilds = AtomicInteger()
    @Volatile var attached: Surface? = null
    @Volatile var position = 0L
    @Volatile var rebuildDelayMs = 0L
    @Volatile var holdSeeks = false

    override fun open(host: PreviewBackendHost, done: Completion<Unit>) {
        this.host = host
        calls += "open"
        done(Result.success(Unit))
    }

    override fun rebuild(plan: RenderPlan, done: Completion<Unit>) {
        calls += "rebuild:${plan.rev}"
        rebuilds.incrementAndGet()
        if (rebuildDelayMs > 0) host.scheduler.schedule(rebuildDelayMs) { done(Result.success(Unit)) } else done(Result.success(Unit))
    }

    override fun attachSurface(surface: Surface, width: Int, height: Int, done: Completion<Unit>) {
        calls += "attach"
        attached = surface
        done(Result.success(Unit))
    }

    override fun detachSurface(done: Completion<Unit>) {
        calls += "detach"
        attached = null
        done(Result.success(Unit))
    }

    override fun play(fromFrame: Long, loop: FrameRange?, done: Completion<Unit>) {
        calls += "play:$fromFrame"
        position = fromFrame
        done(Result.success(Unit))
        host.frameDisplayed(fromFrame)
    }

    override fun pause(done: Completion<Long>) {
        calls += "pause"
        done(Result.success(position))
    }

    override fun seek(k: Long, exact: Boolean, done: Completion<Unit>) {
        calls += "seek:$k:$exact"
        done(Result.success(Unit))
        if (!holdSeeks) {
            position = k
            host.frameDisplayed(k)
        }
    }

    /** Reports frame [k] as displayed (a held seek finishing, or playback advancing). */
    fun show(k: Long) {
        position = k
        host.frameDisplayed(k)
    }

    override fun setRenderSize(width: Int, height: Int) {
        calls += "size:${width}x$height"
    }

    override fun setUseProxies(on: Boolean) = Unit

    override fun capture(done: Completion<PausedFrameRenderer.Captured>) = done(Result.success(PausedFrameRenderer.Captured(1, 1, ByteArray(4))))

    override fun trim(level: CacheTrimLevel) = Unit

    override fun suspendForExport(done: Completion<Unit>) {
        calls += "suspend"
        done(Result.success(Unit))
    }

    override fun resumeAfterExport(done: Completion<Unit>) {
        calls += "resume"
        done(Result.success(Unit))
    }

    override fun release(done: Completion<Unit>) {
        calls += "release"
        done(Result.success(Unit))
    }
}

/** Mean absolute RGB difference of two RGBA frames of the same size (0..255). */
fun meanDiff(a: ByteArray, b: ByteArray): Double {
    require(a.size == b.size) { "sizes differ" }
    var sum = 0L
    var n = 0
    var i = 0
    while (i < a.size) {
        for (c in 0 until 3) sum += kotlin.math.abs((a[i + c].toInt() and 0xFF) - (b[i + c].toInt() and 0xFF))
        n += 3
        i += 4
    }
    return sum.toDouble() / n
}

/** The RGBA of pixel ([x], [y]) of a [w]-wide top-down frame. */
fun pixel(rgba: ByteArray, w: Int, x: Int, y: Int): IntArray {
    val i = (y * w + x) * 4
    return IntArray(4) { rgba[i + it].toInt() and 0xFF }
}
