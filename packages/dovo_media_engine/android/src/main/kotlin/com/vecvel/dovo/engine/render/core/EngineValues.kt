// The engine's own value types: what services take and return, and what the event hub carries
// (ARCH §12.1 to §12.6). They mirror the render API's messages field for field; a host converts at
// its boundary (dovo_render: glue/Messages.kt). Enum `raw` values equal the message enums' (a
// persisted value, e.g. the last microphone permission state, keeps its meaning).

package com.vecvel.dovo.engine.render.core

/** What an export does in the background (ARCH §12.5, D-22). `noBackground` is the API's `none`. */
enum class BackgroundExportKind(val raw: Int) {
    NO_BACKGROUND(0),
    PAUSED(1),
    CONTINUED(2),
    FOREGROUND_SERVICE(3);

    companion object {
        fun ofRaw(raw: Int): BackgroundExportKind? = entries.firstOrNull { it.raw == raw }
    }
}

/** `CacheTrimLevel` (ARCH §12.1, §18.3). */
enum class CacheTrimLevel(val raw: Int) {
    MEMORY_PRESSURE(0),
    BACKGROUND(1),
    CLEAR_ALL(2);

    companion object {
        fun ofRaw(raw: Int): CacheTrimLevel? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * Engine capabilities (ARCH §12.5, D-14, D-22, D-40).
 */
data class EngineCapabilities(
    val supported: Boolean,
    /** `UnsupportedReasons` value when not supported. */
    val unsupportedReason: String? = null,
    val tier: DeviceTier,
    val lowMemoryDevice: Boolean,
    val h264Encode: Boolean,
    val hevcEncode: Boolean,
    val hardwareH264: Boolean,
    val hardwareHevc: Boolean,
    val movContainer: Boolean,
    val maxExportWidth: Long,
    val maxExportHeight: Long,
    /** Highest export fps by output short side. */
    val maxFpsByHeight: Map<Long, Long>,
    /** D-14 cap 1: 2 | 3 | 4 | 6. */
    val maxConcurrentVideoLayers: Long,
    /**
     * D-14 cap 2: Android 2 | 3 | 4 | 6 by tier (AND-01 V-N25; the AND-16 preview engine needs two
     * decoders per slot, so each value is further capped at (codec maxSupportedInstances - 2) / 2);
     * iOS 16.
     */
    val maxVisualSequences: Long,
    /** `GL_MAX_TEXTURE_SIZE` on Android, 16384 on iOS. */
    val maxTextureSize: Long,
    /** 640 | 960 | 1280 | 1920. */
    val maxPreviewLongSide: Long,
    val backgroundKind: BackgroundExportKind,
    val backgroundGpu: Boolean,
    val voiceRecording: Boolean,
    val proxiesRecommended: Boolean,
    val holdFrame: Boolean,
    /**
     * Export rates above the source rate are honoured (true on both platforms; Android: AND-01
     * V-N15, the clock band repeats an adjacent source frame).
     */
    val fpsUpconversion: Boolean,
    val externalDrop: Boolean,
    val minSpeed: Double,
    val maxSpeed: Double,
    val maxAudioSpeed: Double,
    val maxLutSize: Long,
    /** RenderPlan versions the engine decodes. */
    val planVersions: List<Long>
)

/**
 * `PreviewClock` sample (ARCH §12.2).
 */
data class PreviewClock(
    /** `timeOfFrame(k)` of the displayed frame (D-35). */
    val timeUs: Long,
    val playing: Boolean,
    val rate: Double,
    /** seq of the last command this sample reflects. */
    val seq: Long
)

/**
 * A colour with components in 0..1 (`sampleColor`).
 */
data class RgbaColor(
    val red: Double,
    val green: Double,
    val blue: Double,
    val alpha: Double
)

/** Transfer function of a probed video. */
enum class ColorTransfer(val raw: Int) {
    SDR(0),
    HLG(1),
    PQ(2);

    companion object {
        fun ofRaw(raw: Int): ColorTransfer? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `EditCompatibility`: `editable`, or `NotEditable(code, message)`.
 */
data class MediaCompatibility(
    val editable: Boolean,
    /** `container_unsupported_ios`, `codec_unsupported`, `protected_content`, `not_found`, ... */
    val code: String? = null,
    /** Diagnostic text without paths. */
    val message: String? = null
)

/** `ExportDetachedHandoff` (ARCH §12.4, D-39). */
enum class DetachedHandoff(val raw: Int) {
    SAVE_TO_GALLERY(0),
    KEEP_FOR_LATER(1);

    companion object {
        fun ofRaw(raw: Int): DetachedHandoff? = entries.firstOrNull { it.raw == raw }
    }
}

/** Device tier (ARCH §12.5, D-40). */
enum class DeviceTier(val raw: Int) {
    MINIMAL(0),
    LOW(1),
    MID(2),
    HIGH(3);

    companion object {
        fun ofRaw(raw: Int): DeviceTier? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `ExternalDrop` (ARCH §12.4, D-18): position in logical px relative to the Flutter view.
 */
data class MediaDrop(
    val items: List<PickedMedia>,
    val x: Double,
    val y: Double
)

/** `PreviewEditingMode` kinds (ARCH §12.2). */
enum class EditingModeKind(val raw: Int) {
    NORMAL(0),
    CROP_SOURCE(1),
    MATTE(2);

    companion object {
        fun ofRaw(raw: Int): EditingModeKind? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `PreviewEditingMode` (ARCH §12.2); [itemId] is set for `cropSource` and `matte`.
 */
data class EditingMode(
    val kind: EditingModeKind,
    val itemId: String? = null
)

/**
 * `EncodeSettings` (core, D-27).
 */
data class EncodeSettings(
    val container: ExportContainer,
    val codec: VideoCodec,
    val width: Long,
    val height: Long,
    val fps: Long,
    val videoBitrate: Long,
    val audioBitrate: Long,
    val audioSampleRate: Long,
    val audioChannels: Long,
    val keyframeIntervalMs: Long,
    val stripLocation: Boolean
)

/** Which payload field of an [EngineEvent] is set. */
enum class EngineEventKind(val raw: Int) {
    CLOCK(0),
    PREVIEW(1),
    PROGRESS(2),
    JOB_DONE(3),
    FAILURE(4),
    EXPORT_PROGRESS(5),
    RECORDER_LEVEL(6),
    INTERRUPTION(7),
    SIGNAL(8),
    DROP(9),
    LEASE_EXPIRING(10),
    RECORDING_CHANGED(11);

    companion object {
        fun ofRaw(raw: Int): EngineEventKind? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * One multiplexed engine event; [kind] says which payload field is set.
 */
data class EngineEvent(
    val kind: EngineEventKind,
    /** Preview session (clock, preview, session failures). */
    val sessionId: String? = null,
    /** Job, export, recording or background lease id. */
    val jobId: String? = null,
    val clock: PreviewClock? = null,
    val previewEvent: PreviewEvent? = null,
    val progress: Double? = null,
    val jobDone: JobResult? = null,
    val failure: EngineFailure? = null,
    val exportProgress: ExportProgress? = null,
    val recorderLevel: Double? = null,
    val interruption: RecordingInterruption? = null,
    val signal: EngineSignal? = null,
    val drop: MediaDrop? = null,
    /** `recordingChanged` (INT-07): whether a voice recording is capturing now. */
    val recording: Boolean? = null
)

/** `ExportContainer` (core). */
enum class ExportContainer(val raw: Int) {
    MP4(0),
    MOV(1);

    companion object {
        fun ofRaw(raw: Int): ExportContainer? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * One entry of `ExportHostApi.activeJobs` (ARCH §12.4, D-22, D-39). Fields by state: running
 * (none), resumable (doneFraction), interrupted (none), completedWhileDetached (result when the
 * file was kept, savedToGallery, savedUri, settings).
 */
data class ExportJobRecord(
    val jobId: String,
    val state: ExportJobStateKind,
    val doneFraction: Double? = null,
    val result: ExportResult? = null,
    val savedToGallery: Boolean,
    val savedUri: String? = null,
    val settings: EncodeSettings? = null
)

/** Kinds of `ExportJobState` (ARCH §12.4, D-22, D-39). */
enum class ExportJobStateKind(val raw: Int) {
    RUNNING(0),
    RESUMABLE(1),
    INTERRUPTED(2),
    COMPLETED_WHILE_DETACHED(3);

    companion object {
        fun ofRaw(raw: Int): ExportJobStateKind? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * Localized texts of the export and background-work notifications (INT-07, ARCH §12.4). Android
 * shows them in the foreground-service and completion notifications and names its channels with
 * them; iOS shows no export notification and ignores them. `{percent}` in [exportingProgress] and
 * [workingProgress] and `{count}` in [more] are replaced natively.
 */
data class NotificationTexts(
    /** Title when the job has none ("Exporting video"). */
    val exportTitle: String,
    /** Title of a background-work lease without one ("Working in the background"). */
    val workTitle: String,
    /** Text without a known progress ("Exporting"). */
    val exporting: String,
    /** Text with progress ("Exporting · {percent}%"). */
    val exportingProgress: String,
    /** Lease text without progress ("Working"). */
    val working: String,
    /** Lease text with progress ("Working · {percent}%"). */
    val workingProgress: String,
    /** The Cancel action. */
    val cancel: String,
    /** Completion title after a detached save to the gallery ("Saved to Gallery"). */
    val savedToGallery: String,
    /** Completion title otherwise ("Export finished"). */
    val exportFinished: String,
    /** Further jobs not shown ("+{count} more"). */
    val more: String,
    val progressChannelName: String,
    val progressChannelDescription: String,
    val doneChannelName: String,
    val doneChannelDescription: String
)

/** `ExportPhase` (ARCH §12.4). */
enum class ExportPhase(val raw: Int) {
    PREPARING(0),
    RENDERING(1),
    FINISHING(2);

    companion object {
        fun ofRaw(raw: Int): ExportPhase? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `ExportPreflight` (ARCH §12.4).
 */
data class ExportPreflight(
    val ok: Boolean,
    val maxHeightForPlan: Long? = null,
    val warnings: List<ExportWarning>
)

/**
 * `ExportProgress` (ARCH §12.4).
 */
data class ExportProgress(
    val phase: ExportPhase,
    val fraction: Double,
    val framesDone: Long,
    val framesTotal: Long,
    val backgrounded: Boolean,
    val pausedInBackground: Boolean,
    val warnings: List<ExportWarning>
)

/**
 * `ExportResult` (ARCH §12.4).
 */
data class ExportResult(
    val path: String,
    val bytes: Long,
    val durationUs: Long,
    val videoEncoderName: String,
    val hardwareEncoder: Boolean
)

/**
 * `ExportWarning` (ARCH §12.4).
 */
data class ExportWarning(
    val code: String,
    val message: String
)

/**
 * `ExtractedSpeechAudio` (16 kHz s16 mono WAV).
 */
data class ExtractedSpeechAudio(
    val path: String,
    val frames: Long,
    val durationUs: Long,
    val sourceChannels: Long,
    val sourceSampleRate: Long,
    val codec: String
)

/**
 * A typed engine failure (`EngineFailure`) carried by events.
 */
data class EngineFailure(
    /** `EngineErrorCode.name`; unknown names map to `internal`. */
    val code: String,
    /** Debug text without paths. */
    val message: String,
    val itemId: String? = null,
    val mediaFingerprint: String? = null,
    val retryable: Boolean
)

/** `FileHandoffOutcome` (ARCH §12.4). */
enum class FileHandoffOutcome(val raw: Int) {
    DONE(0),
    CANCELLED(1),
    DENIED(2),
    FAILED(3);

    companion object {
        fun ofRaw(raw: Int): FileHandoffOutcome? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `FileHandoffResult` (ARCH §12.4).
 */
data class FileHandoffResult(
    val outcome: FileHandoffOutcome,
    val savedUri: String? = null
)

/**
 * `GeneratedAsset` (proxy, reverse, freeze).
 */
data class GeneratedAsset(
    val path: String,
    val sizeBytes: Long,
    val durationUs: Long? = null
)

/**
 * Engine job kinds (ARCH §12.3, §12.4). `export` jobs are started by `ExportHostApi`;
 * `renderPreview` (D-45, INT-06) renders a range plan into the render-preview cache.
 */
enum class JobKind(val raw: Int) {
    WAVEFORM(0),
    PROXY(1),
    REVERSE(2),
    FREEZE(3),
    SPEECH_AUDIO(4),
    EXPORT(5),
    RENDER_PREVIEW(6);

    companion object {
        fun ofRaw(raw: Int): JobKind? = entries.firstOrNull { it.raw == raw }
    }
}

/** `JobPriority` (ARCH §12.3). */
enum class JobPriority(val raw: Int) {
    INTERACTIVE(0),
    NORMAL(1),
    BACKGROUND(2);

    companion object {
        fun ofRaw(raw: Int): JobPriority? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `JobsHostApi.startJob` request. Fields by kind: waveform (media, audioStream), proxy (media),
 * reverse (media, sourceStartUs, sourceEndUs, outputPath), freeze (media, sourceTimeUs,
 * outputPath), speechAudio (media, sourceStartUs, sourceEndUs, outputPath, audioStream),
 * renderPreview (plan, outputPath inside `<cache>/dovo/editor/renders/`; [media] is unused
 * and carries the output file, D-45).
 */
data class JobRequest(
    val kind: JobKind,
    val media: ResolvedMedia,
    val priority: JobPriority,
    val audioStream: Long? = null,
    val sourceStartUs: Long? = null,
    val sourceEndUs: Long? = null,
    val sourceTimeUs: Long? = null,
    val outputPath: String? = null,
    /**
     * renderPreview: the range plan as UTF-8 JSON (`PlanTransport.encodePlan`; a preview plan cut
     * to the range, times relative to its start).
     */
    val plan: ByteArray? = null
) {
    /** Byte arrays compare by content. */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is JobRequest) return false
        return kind == other.kind &&
            media == other.media &&
            priority == other.priority &&
            audioStream == other.audioStream &&
            sourceStartUs == other.sourceStartUs &&
            sourceEndUs == other.sourceEndUs &&
            sourceTimeUs == other.sourceTimeUs &&
            outputPath == other.outputPath &&
            plan.contentEquals(other.plan)
    }

    override fun hashCode(): Int {
        var h = kind.hashCode()
        h = 31 * h + media.hashCode()
        h = 31 * h + priority.hashCode()
        h = 31 * h + audioStream.hashCode()
        h = 31 * h + sourceStartUs.hashCode()
        h = 31 * h + sourceEndUs.hashCode()
        h = 31 * h + sourceTimeUs.hashCode()
        h = 31 * h + outputPath.hashCode()
        h = 31 * h + plan.contentHashCode()
        return h
    }
}

/**
 * Result of a finished job (`jobDone` event): the field matching [kind] is set.
 */
data class JobResult(
    val kind: JobKind,
    /** proxy, reverse, freeze. */
    val asset: GeneratedAsset? = null,
    /** waveform. */
    val peaks: WaveformPeaks? = null,
    /** speechAudio. */
    val speech: ExtractedSpeechAudio? = null,
    /** export. */
    val exportResult: ExportResult? = null
)

/**
 * `LookSpec` (ARCH §12.2).
 */
data class LookSpec(
    val id: String,
    /** `file://` URI of the `.vlut`. */
    val lutUri: String,
    val lutSize: Long,
    val intensity: Double
)

/**
 * Loop range of `play` (plan µs, half-open).
 */
data class LoopRange(
    val startUs: Long,
    val endUs: Long
)

/** Kind of a probed file. The engine only probes videos, audio files and images. */
enum class MediaKind(val raw: Int) {
    VIDEO(0),
    AUDIO(1),
    IMAGE(2);

    companion object {
        fun ofRaw(raw: Int): MediaKind? = entries.firstOrNull { it.raw == raw }
    }
}

/** `MediaPickKind` (ARCH §12.4). `font` (AIS-24): `.ttf` / `.otf`, Files source only. */
enum class MediaPickKind(val raw: Int) {
    VIDEO(0),
    AUDIO(1),
    IMAGE(2),
    LUT(3),
    SUBTITLE(4),
    FONT(5);

    companion object {
        fun ofRaw(raw: Int): MediaPickKind? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `MediaPickRequest` (ARCH §12.4).
 */
data class MediaPickRequest(
    val source: MediaPickSource,
    val kinds: List<MediaPickKind>,
    val multiple: Boolean
)

/** `MediaPickSource` (ARCH §12.4). */
enum class MediaPickSource(val raw: Int) {
    PHOTOS(0),
    FILES(1);

    companion object {
        fun ofRaw(raw: Int): MediaPickSource? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * A file to stat or hash: a URI plus the iOS bookmark that grants access to it, if any.
 */
data class MediaRef(
    val uri: String,
    val bookmark: ByteArray? = null
) {
    /** Byte arrays compare by content. */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is MediaRef) return false
        return uri == other.uri &&
            bookmark.contentEquals(other.bookmark)
    }

    override fun hashCode(): Int {
        var h = uri.hashCode()
        h = 31 * h + bookmark.contentHashCode()
        return h
    }
}

/**
 * `MediaStat` (core).
 */
data class MediaStat(
    val sizeBytes: Long,
    val modifiedMs: Long? = null
)

/** `MicPermission` (ARCH §12.4). */
enum class MicPermission(val raw: Int) {
    UNDETERMINED(0),
    GRANTED(1),
    DENIED(2),
    PERMANENTLY_DENIED(3);

    companion object {
        fun ofRaw(raw: Int): MicPermission? = entries.firstOrNull { it.raw == raw }
    }
}

/** Where a picked or dropped item came from (core `MediaOrigin` subset). */
enum class PickOrigin(val raw: Int) {
    PHOTOS(0),
    FILES(1),
    DROP(2);

    companion object {
        fun ofRaw(raw: Int): PickOrigin? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `PickedMedia` (core, ARCH §9.1).
 */
data class PickedMedia(
    val uri: String,
    val displayName: String,
    val origin: PickOrigin,
    /** App-owned copy under `work/picks/` or `work/drops/`. */
    val isTemporaryCopy: Boolean,
    val bookmark: ByteArray? = null,
    val sizeBytes: Long? = null
) {
    /** Byte arrays compare by content. */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PickedMedia) return false
        return uri == other.uri &&
            displayName == other.displayName &&
            origin == other.origin &&
            isTemporaryCopy == other.isTemporaryCopy &&
            bookmark.contentEquals(other.bookmark) &&
            sizeBytes == other.sizeBytes
    }

    override fun hashCode(): Int {
        var h = uri.hashCode()
        h = 31 * h + displayName.hashCode()
        h = 31 * h + origin.hashCode()
        h = 31 * h + isTemporaryCopy.hashCode()
        h = 31 * h + bookmark.contentHashCode()
        h = 31 * h + sizeBytes.hashCode()
        return h
    }
}

/**
 * `PlanAck` (ARCH §12.2).
 */
data class PlanAck(
    val rev: Long,
    val structural: Boolean,
    val applyMs: Long
)

/**
 * `PowerState` (ARCH §12.4, D-45).
 */
data class PowerState(
    val charging: Boolean,
    val lowPowerMode: Boolean
)

/**
 * `PreviewConfig` (ARCH §12.2).
 */
data class PreviewConfig(
    val canvasWidth: Long,
    val canvasHeight: Long,
    val fps: Long,
    val quality: PreviewQuality,
    val useProxies: Boolean
)

/** Preview lifecycle events (ARCH §12.2). `frameSize` reports a new rendered frame size. */
enum class PreviewEventKind(val raw: Int) {
    FIRST_FRAME(0),
    FRAME_SIZE(1),
    STALLED(2),
    RECOVERED(3),
    DEGRADED(4),
    SURFACE_LOST(5),
    FAILED(6);

    companion object {
        fun ofRaw(raw: Int): PreviewEventKind? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `PreviewEvent` (ARCH §12.2): [quality] for `degraded`, [width]/[height] for `frameSize` and
 * `firstFrame`, [failure] for `failed`.
 */
data class PreviewEvent(
    val kind: PreviewEventKind,
    val quality: PreviewQuality? = null,
    val width: Long? = null,
    val height: Long? = null,
    val failure: EngineFailure? = null
)

/**
 * Reply of `PreviewHostApi.open`.
 */
data class PreviewOpened(
    val sessionId: String,
    val textureId: Long
)

/** `PreviewQuality` (ARCH §12.2). */
enum class PreviewQuality(val raw: Int) {
    AUTO(0),
    FULL(1),
    HALF(2),
    QUARTER(3);

    companion object {
        fun ofRaw(raw: Int): PreviewQuality? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `MediaProbe` (core, D-27).
 */
data class MediaProbe(
    val kind: MediaKind,
    val durationUs: Long,
    val hasVideo: Boolean,
    val hasAudio: Boolean,
    /** Display size (rotation applied). */
    val width: Long? = null,
    val height: Long? = null,
    /** 0 | 90 | 180 | 270. */
    val rotation: Long,
    /** Integer project rate nearest to the source rate (29.97 -> 30). */
    val nominalFrameRate: Long? = null,
    /** Measured average fps (display only). */
    val nominalFps: Double? = null,
    val variableFrameRate: Boolean,
    val container: String? = null,
    val videoCodec: String? = null,
    val audioCodec: String? = null,
    val audioStreams: Long,
    val channels: Long? = null,
    val sampleRate: Long? = null,
    val bitDepth: Long? = null,
    val transfer: ColorTransfer,
    val sizeBytes: Long,
    val editable: Boolean,
    /** Machine-readable issue codes. */
    val issues: List<String>
)

/** `ProxyStatus` (ARCH §12.3). `noProxy` is the API's `none`. */
enum class ProxyStatus(val raw: Int) {
    NO_PROXY(0),
    QUEUED(1),
    RUNNING(2),
    READY(3),
    FAILED(4);

    companion object {
        fun ofRaw(raw: Int): ProxyStatus? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `RecordedAsset` (ARCH §12.4).
 */
data class RecordedAsset(
    val path: String,
    val durationUs: Long,
    val startLatencyUs: Long
)

/** `RecordingInterruption` (ARCH §12.4). */
enum class RecordingInterruption(val raw: Int) {
    INTERRUPTED(0),
    ROUTE_CHANGED(1),
    DEVICE_REMOVED(2);

    companion object {
        fun ofRaw(raw: Int): RecordingInterruption? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `RenderedRange` (ARCH §12.2, D-45): a render-preview file covering `[startUs, endUs)` of the
 * session's plan.
 */
data class RenderedRangeSpec(
    val startUs: Long,
    val endUs: Long,
    /** `file://` URI of a file in `<cache>/dovo/editor/renders/`. */
    val uri: String,
    /** CORE-37 range hash the file was rendered for. */
    val hash: String
)

/**
 * `ResolvedMedia` / `EngineMedia` (core, D-27).
 */
data class ResolvedMedia(
    /** `file://` or `content://` URI. */
    val uri: String,
    /** quickHash of the original (cache key). */
    val fingerprint: String,
    /** iOS security-scoped bookmark; access is refcounted natively. */
    val bookmark: ByteArray? = null,
    val isProxy: Boolean
) {
    /** Byte arrays compare by content. */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ResolvedMedia) return false
        return uri == other.uri &&
            fingerprint == other.fingerprint &&
            bookmark.contentEquals(other.bookmark) &&
            isProxy == other.isProxy
    }

    override fun hashCode(): Int {
        var h = uri.hashCode()
        h = 31 * h + fingerprint.hashCode()
        h = 31 * h + bookmark.contentHashCode()
        h = 31 * h + isProxy.hashCode()
        return h
    }
}

/**
 * `SeekAck` (ARCH §12.2, D-35).
 */
data class SeekAck(
    val requestedUs: Long,
    /** `timeOfFrame(displayedFrame)`. */
    val displayedFrameTimeUs: Long,
    val displayedFrame: Long,
    val seq: Long
)

/**
 * Engine-wide signals (ARCH §12.1). `powerStateChanged` (D-45, INT-06) carries
 * [EngineSignal.powerState].
 */
enum class EngineSignalKind(val raw: Int) {
    MEMORY_WARNING(0),
    THERMAL(1),
    POWER_STATE_CHANGED(2);

    companion object {
        fun ofRaw(raw: Int): EngineSignalKind? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `EngineSignal` (ARCH §12.1): [thermalLevel] for `thermal`, [powerState] for
 * `powerStateChanged`.
 */
data class EngineSignal(
    val kind: EngineSignalKind,
    val thermalLevel: ThermalLevel? = null,
    val powerState: PowerState? = null
)

/** `ThermalLevel` (ARCH §12.1). */
enum class ThermalLevel(val raw: Int) {
    NOMINAL(0),
    FAIR(1),
    SERIOUS(2),
    CRITICAL(3);

    companion object {
        fun ofRaw(raw: Int): ThermalLevel? = entries.firstOrNull { it.raw == raw }
    }
}

/** `ThumbPriority` (ARCH §12.3). */
enum class ThumbPriority(val raw: Int) {
    VISIBLE(0),
    PREFETCH(1),
    BACKGROUND(2);

    companion object {
        fun ofRaw(raw: Int): ThumbPriority? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `ThumbnailRequest` (ARCH §12.3).
 */
data class ThumbnailRequest(
    val media: ResolvedMedia,
    val intervalMs: Long,
    val tileIndex: Long,
    val heightPx: Long,
    val framesPerTile: Long,
    val proxy: Boolean
)

/**
 * `ThumbnailTile` (ARCH §12.3): one JPEG strip.
 */
data class ThumbnailTile(
    val encoded: ByteArray,
    val frames: Long,
    val frameWidthPx: Long
) {
    /** Byte arrays compare by content. */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ThumbnailTile) return false
        return encoded.contentEquals(other.encoded) &&
            frames == other.frames &&
            frameWidthPx == other.frameWidthPx
    }

    override fun hashCode(): Int {
        var h = encoded.contentHashCode()
        h = 31 * h + frames.hashCode()
        h = 31 * h + frameWidthPx.hashCode()
        return h
    }
}

/** `VideoCodec` (core). */
enum class VideoCodec(val raw: Int) {
    H264(0),
    HEVC(1);

    companion object {
        fun ofRaw(raw: Int): VideoCodec? = entries.firstOrNull { it.raw == raw }
    }
}

/**
 * `WaveformPeaks`: interleaved int8 (min, max) pairs, sent as bytes.
 */
data class WaveformPeaks(
    /** Int8 values reinterpreted as bytes. */
    val minMax: ByteArray,
    val durationUs: Long,
    val pairsPerSecond: Long
) {
    /** Byte arrays compare by content. */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is WaveformPeaks) return false
        return minMax.contentEquals(other.minMax) &&
            durationUs == other.durationUs &&
            pairsPerSecond == other.pairsPerSecond
    }

    override fun hashCode(): Int {
        var h = minMax.contentHashCode()
        h = 31 * h + durationUs.hashCode()
        h = 31 * h + pairsPerSecond.hashCode()
        return h
    }
}
