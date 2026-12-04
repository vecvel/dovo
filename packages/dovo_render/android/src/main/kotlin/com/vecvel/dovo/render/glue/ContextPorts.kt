// OWNER: ENG-08 (frozen by ENG-06, D-42; amended by INT-06: D-45 render-preview routes)
//
// Production ports: delegate each host API call to the service classes of ARCH §4.4 held by the
// process EngineContext (D-33 placeholders until AND-02..AND-17 land). Glue-local behaviour that no
// service ticket owns lives here too: freeBytes (StatFs), cache-trim fan-out, and preview session
// lookup. The D-45 render-preview calls (INT-06) go to AND-18's `preview/render/` services
// (placeholders failing with `notSupportedOnDevice` until AND-18 lands), one instance per process
// context (`RenderPreviewServices.of(ctx)`). INT-07: notification texts go to
// `export/ExportNotificationTexts`, isRecording to the voice recorder, materializePick to
// `platform/PickMaterializer`. Arguments and results cross as engine values; each port converts at
// the call (glue/Messages.kt), once per host call.

package com.vecvel.dovo.render.glue

import android.os.StatFs
import com.vecvel.dovo.engine.render.core.Completion
import com.vecvel.dovo.engine.render.core.EngineContext
import com.vecvel.dovo.engine.render.core.EngineErrorCode
import com.vecvel.dovo.engine.render.core.EngineException
import com.vecvel.dovo.engine.render.core.Paths
import com.vecvel.dovo.engine.render.core.fail
import com.vecvel.dovo.engine.render.core.succeed
import com.vecvel.dovo.render.pigeon.CacheTrimLevelMsg
import com.vecvel.dovo.render.pigeon.CapabilitiesMsg
import com.vecvel.dovo.render.pigeon.ColorMsg
import com.vecvel.dovo.render.pigeon.CompatibilityMsg
import com.vecvel.dovo.render.pigeon.DetachedHandoffMsg
import com.vecvel.dovo.render.pigeon.EditingModeMsg
import com.vecvel.dovo.render.pigeon.EncodeSettingsMsg
import com.vecvel.dovo.engine.render.export.ExportNotificationTexts
import com.vecvel.dovo.render.pigeon.ExportJobRecordMsg
import com.vecvel.dovo.render.pigeon.ExportNotificationTextsMsg
import com.vecvel.dovo.render.pigeon.ExportPreflightMsg
import com.vecvel.dovo.render.pigeon.FileHandoffResultMsg
import com.vecvel.dovo.render.pigeon.JobPriorityMsg
import com.vecvel.dovo.render.pigeon.JobRequestMsg
import com.vecvel.dovo.render.pigeon.LookSpecMsg
import com.vecvel.dovo.render.pigeon.LoopMsg
import com.vecvel.dovo.render.pigeon.MediaPickRequestMsg
import com.vecvel.dovo.render.pigeon.MediaRefMsg
import com.vecvel.dovo.render.pigeon.MediaStatMsg
import com.vecvel.dovo.render.pigeon.MicPermissionMsg
import com.vecvel.dovo.render.pigeon.PickedMediaMsg
import com.vecvel.dovo.render.pigeon.PlanAckMsg
import com.vecvel.dovo.render.pigeon.PowerStateMsg
import com.vecvel.dovo.render.pigeon.PreviewConfigMsg
import com.vecvel.dovo.render.pigeon.PreviewOpenedMsg
import com.vecvel.dovo.render.pigeon.PreviewQualityMsg
import com.vecvel.dovo.render.pigeon.ProbeMsg
import com.vecvel.dovo.render.pigeon.ProxyStatusMsg
import com.vecvel.dovo.render.pigeon.RecordedAssetMsg
import com.vecvel.dovo.render.pigeon.RenderedRangeMsg
import com.vecvel.dovo.render.pigeon.ResolvedMediaMsg
import com.vecvel.dovo.render.pigeon.SeekAckMsg
import com.vecvel.dovo.render.pigeon.ThumbPriorityMsg
import com.vecvel.dovo.render.pigeon.ThumbnailRequestMsg
import com.vecvel.dovo.render.pigeon.ThumbnailTileMsg
import com.vecvel.dovo.engine.render.platform.PickMaterializer
import com.vecvel.dovo.engine.render.preview.PreviewSession
import com.vecvel.dovo.engine.render.preview.render.RenderPreviewServices
import java.io.File

/** [EngineRootPort] over the engine context. */
class ContextEngineRootPort(private val ctx: EngineContext) : EngineRootPort {
    override val paths: Paths? get() = ctx.pathsOrNull

    override fun installRoots(paths: Paths, done: Completion<Unit>) {
        ctx.installRoots(paths)
        done.succeed(Unit)
    }

    override fun capabilities(done: Completion<CapabilitiesMsg>) = ctx.capabilities.load(done.of { it.toMsg() })

    override fun compatibility(uri: String, done: Completion<CompatibilityMsg>) = ctx.compatibility.check(uri, done.of { it.toMsg() })

    override fun probe(media: ResolvedMediaMsg, done: Completion<ProbeMsg>) = ctx.probe.probe(media.toEngine(), done.of { it.toMsg() })

    override fun freeBytes(path: String, done: Completion<Long>) {
        var dir: File? = File(path)
        while (dir != null && !dir.exists()) dir = dir.parentFile
        if (dir == null) throw EngineException(EngineErrorCode.io, "no existing directory for the volume")
        done.succeed(StatFs(dir.path).availableBytes)
    }

    override fun trimCaches(level: CacheTrimLevelMsg) {
        // Before `initialize` no cache exists; do not start lanes or services just to trim nothing.
        if (ctx.pathsOrNull == null) return
        val engineLevel = level.toEngine()
        val threads = ctx.threads
        threads.jobs.execute { guarded { ctx.thumbnails.trim(engineLevel) } }
        threads.preview.execute {
            guarded { ctx.previews.trim(engineLevel) }
            guarded { ctx.sourceFrames.trim(engineLevel) }
        }
        threads.io.execute { guarded { ctx.diskCache.trim(engineLevel) } }
    }

    /** M-19: English defaults from a default-config engine keep another engine's localized texts. */
    override fun setExportTexts(texts: ExportNotificationTextsMsg) {
        ExportNotificationTexts.setFromInitialize(texts.toEngine())
    }

    private inline fun guarded(block: () -> Unit) {
        try {
            block()
        } catch (t: Throwable) {
            GlueLog.warn("trimCaches", t)
        }
    }
}

/** [PreviewPort] over the session manager, for the Flutter engine that owns [surfaces]. */
class ContextPreviewPort(private val ctx: EngineContext, private val surfaces: FlutterPreviewSurfaces) : PreviewPort {
    private fun <T> withSession(sessionId: String, done: Completion<T>, block: (PreviewSession) -> Unit) {
        val session = ctx.previews.get(sessionId)
        if (session == null) done.fail(unknownSession()) else block(session)
    }

    override fun open(config: PreviewConfigMsg, done: Completion<PreviewOpenedMsg>) = ctx.previews.open(config.toEngine(), surfaces, done.of { it.toMsg() })

    override fun setPlan(sessionId: String, plan: ByteArray, done: Completion<PlanAckMsg>) =
        withSession(sessionId, done) { it.setPlan(plan, done.of { a -> a.toMsg() }) }

    override fun applyPatch(sessionId: String, patch: ByteArray, done: Completion<PlanAckMsg>) =
        withSession(sessionId, done) { it.applyPatch(patch, done.of { a -> a.toMsg() }) }

    override fun setTransient(sessionId: String, itemId: String, params: ByteArray) {
        ctx.previews.get(sessionId)?.setTransient(itemId, params)
    }

    override fun clearTransient(sessionId: String, itemId: String) {
        ctx.previews.get(sessionId)?.clearTransient(itemId)
    }

    override fun play(sessionId: String, loop: LoopMsg?, done: Completion<Long>) = withSession(sessionId, done) { it.play(loop?.toEngine(), done) }

    override fun pause(sessionId: String, done: Completion<Long>) = withSession(sessionId, done) { it.pause(done) }

    override fun seek(sessionId: String, timeUs: Long, exact: Boolean, done: Completion<SeekAckMsg>) =
        withSession(sessionId, done) { it.seek(timeUs, exact, done.of { a -> a.toMsg() }) }

    override fun setQuality(sessionId: String, quality: PreviewQualityMsg, done: Completion<Unit>) =
        withSession(sessionId, done) { it.setQuality(quality.toEngine(), done) }

    override fun setUseProxies(sessionId: String, on: Boolean, done: Completion<Unit>) =
        withSession(sessionId, done) { it.setUseProxies(on, done) }

    override fun setEditingMode(sessionId: String, mode: EditingModeMsg, done: Completion<Unit>) =
        withSession(sessionId, done) { it.setEditingMode(mode.toEngine(), done) }

    override fun showSourceFrame(sessionId: String, media: ResolvedMediaMsg, sourceTimeUs: Long, done: Completion<Unit>) =
        withSession(sessionId, done) { it.showSourceFrame(media.toEngine(), sourceTimeUs, done) }

    override fun sampleColor(sessionId: String, itemId: String, x: Double, y: Double, done: Completion<ColorMsg?>) =
        withSession(sessionId, done) { it.sampleColor(itemId, x, y, done.of { c -> c?.toMsg() }) }

    override fun renderLookStills(
        sessionId: String,
        itemId: String,
        looks: List<LookSpecMsg>,
        heightPx: Long,
        done: Completion<List<ByteArray>>,
    ) = withSession(sessionId, done) { it.renderLookStills(itemId, looks.map { l -> l.toEngine() }, heightPx, done) }

    override fun refresh(sessionId: String, done: Completion<Unit>) = withSession(sessionId, done) { it.refresh(done) }

    override fun debugCaptureFrame(sessionId: String, done: Completion<ByteArray>) =
        withSession(sessionId, done) { it.debugCaptureFrame(done) }

    override fun dispose(sessionId: String, done: Completion<Unit>) {
        val session = ctx.previews.get(sessionId)
        if (session == null) done.succeed(Unit) else session.dispose(done)
    }

    override fun releaseAll() = ctx.previews.releaseAll(surfaces)

    override fun setRenderedRanges(sessionId: String, ranges: List<RenderedRangeMsg>, done: Completion<Unit>) =
        RenderPreviewServices.of(ctx).renderedRanges.setRenderedRanges(sessionId, ranges.map { it.toEngine() }, done)

    private fun unknownSession() = EngineException(EngineErrorCode.internal, "unknown preview session")
}

/** [JobsPort] over thumbnails, the job registry and the proxy registry. */
class ContextJobsPort(private val ctx: EngineContext) : JobsPort {
    override fun thumbnailTile(requestId: String, request: ThumbnailRequestMsg, priority: ThumbPriorityMsg, done: Completion<ThumbnailTileMsg>) =
        ctx.thumbnails.requestTile(requestId, request.toEngine(), priority.toEngine(), done.of { it.toMsg() })

    override fun cancelThumbnail(requestId: String) = ctx.thumbnails.cancel(requestId)

    override fun startJob(request: JobRequestMsg, done: Completion<String>) = ctx.jobs.start(request.toEngine(), done)

    override fun cancelJob(jobId: String) = ctx.jobs.cancel(jobId)

    override fun setJobPriority(jobId: String, priority: JobPriorityMsg) = ctx.jobs.setPriority(jobId, priority.toEngine())

    override fun proxyStatus(fingerprint: String, done: Completion<ProxyStatusMsg>) = ctx.proxies.status(fingerprint, done.of { it.toMsg() })

    override fun startRenderPreview(request: JobRequestMsg, plan: ByteArray, outputPath: String, done: Completion<String>) =
        RenderPreviewServices.of(ctx).jobs.start(request.toEngine(), plan, outputPath, done)
}

/** [ExportPort] over the export coordinator. */
class ContextExportPort(private val ctx: EngineContext) : ExportPort {
    override fun preflight(plan: ByteArray, settings: EncodeSettingsMsg, done: Completion<ExportPreflightMsg>) =
        ctx.exports.preflight(plan, settings.toEngine(), done.of { it.toMsg() })

    override fun start(
        plan: ByteArray,
        settings: EncodeSettingsMsg,
        outputPath: String,
        title: String,
        whenDetached: DetachedHandoffMsg,
        done: Completion<String>,
    ) = ctx.exports.start(plan, settings.toEngine(), outputPath, title, whenDetached.toEngine(), done)

    override fun cancel(jobId: String, done: Completion<Unit>) = ctx.exports.cancel(jobId, done)

    override fun activeJobs(done: Completion<List<ExportJobRecordMsg>>) = ctx.exports.activeJobs(done.of { jobs -> jobs.map { it.toMsg() } })

    override fun consumeJobRecord(jobId: String) = ctx.exports.consumeJobRecord(jobId)

    override fun setExportTexts(texts: ExportNotificationTextsMsg) = ExportNotificationTexts.set(texts.toEngine())
}

/** [RecorderPort] over the voice recorder. */
class ContextRecorderPort(private val ctx: EngineContext) : RecorderPort {
    override fun permission(done: Completion<MicPermissionMsg>) = ctx.recorder.permission(done.of { it.toMsg() })

    override fun requestPermission(done: Completion<MicPermissionMsg>) = ctx.recorder.requestPermission(done.of { it.toMsg() })

    override fun openSettings(done: Completion<Unit>) = ctx.recorder.openSettings(done)

    override fun start(outputPath: String, done: Completion<String>) = ctx.recorder.start(outputPath, done)

    override fun stop(recordingId: String, done: Completion<RecordedAssetMsg>) = ctx.recorder.stop(recordingId, done.of { it.toMsg() })

    override fun cancel(recordingId: String, done: Completion<Unit>) = ctx.recorder.cancel(recordingId, done)

    override fun isRecording(done: Completion<Boolean>) = done.succeed(ctx.recorder.isRecording)
}

/** [PlatformPort] over pickers, handoff, media access, permissions, leases and the drop target. */
class ContextPlatformPort(private val ctx: EngineContext) : PlatformPort {
    /** This Flutter engine's pick copies (M-16: cancelled when the engine detaches). */
    private val materializer = PickMaterializer(ctx)

    /** Cancels the pick copies this engine started (GlueRegistrar.detach). */
    fun cancelMaterializations() = materializer.cancelAll()

    override fun pick(request: MediaPickRequestMsg, done: Completion<List<PickedMediaMsg>>) = ctx.picker.pick(request.toEngine(), done.of { picked -> picked.map { it.toMsg() } })

    override fun saveToPhotos(path: String, done: Completion<FileHandoffResultMsg>) = ctx.mediaStore.saveToPhotos(path, done.of { it.toMsg() })

    override fun saveToFiles(path: String, suggestedName: String, done: Completion<FileHandoffResultMsg>) =
        ctx.fileHandoff.saveToFiles(path, suggestedName, done.of { it.toMsg() })

    override fun share(path: String, done: Completion<FileHandoffResultMsg>) = ctx.fileHandoff.share(path, done.of { it.toMsg() })

    override fun persistUriGrant(uri: String, done: Completion<Unit>) = ctx.mediaAccess.persistUriGrant(uri, done)

    override fun releaseUriGrant(uri: String, done: Completion<Unit>) = ctx.mediaAccess.releaseUriGrant(uri, done)

    override fun remainingGrantBudget(done: Completion<Long>) = ctx.mediaAccess.remainingGrantBudget(done)

    override fun stat(media: MediaRefMsg, done: Completion<MediaStatMsg?>) = ctx.mediaAccess.stat(media.toEngine(), done.of { it?.toMsg() })

    override fun quickHash(media: MediaRefMsg, done: Completion<String>) = ctx.mediaAccess.quickHash(media.toEngine(), done)

    override fun requestNotificationPermission(done: Completion<Boolean>) = ctx.permissions.requestNotificationPermission(done)

    override fun acquireBackground(title: String, done: Completion<String?>) = ctx.backgroundGuard.acquire(title, done)

    override fun updateBackground(leaseId: String, progress: Double, done: Completion<Unit>) =
        ctx.backgroundGuard.update(leaseId, progress, done)

    override fun releaseBackground(leaseId: String, done: Completion<Unit>) = ctx.backgroundGuard.release(leaseId, done)

    override fun setDropTargetEnabled(enabled: Boolean, done: Completion<Unit>) = ctx.dropTarget.setEnabled(enabled, done)

    override fun powerState(done: Completion<PowerStateMsg>) = RenderPreviewServices.of(ctx).power.powerState(done.of { it.toMsg() })

    /** Hands off to the copy thread at once (M-16); dovo-io stays free during the copy. */
    override fun materializePick(uri: String, intoDir: File, done: Completion<String>) =
        materializer.materialize(uri, intoDir, done)
}

/** A completion of engine values that answers this one with their messages. */
private inline fun <E, M> Completion<M>.of(crossinline convert: (E) -> M): Completion<E> = { result -> this(result.map { convert(it) }) }
