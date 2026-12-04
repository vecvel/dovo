// Conversions between the Pigeon messages and the media engine's own values (core/EngineValues.kt):
// `toEngine()` on what Dart sends, `toMsg()` on what the engine replies and emits. Field for field;
// byte arrays and lists pass through as they are.

package com.vecvel.dovo.render.glue

import com.vecvel.dovo.engine.render.core.BackgroundExportKind
import com.vecvel.dovo.engine.render.core.CacheTrimLevel
import com.vecvel.dovo.engine.render.core.ColorTransfer
import com.vecvel.dovo.engine.render.core.DetachedHandoff
import com.vecvel.dovo.engine.render.core.DeviceTier
import com.vecvel.dovo.engine.render.core.EditingMode
import com.vecvel.dovo.engine.render.core.EditingModeKind
import com.vecvel.dovo.engine.render.core.EncodeSettings
import com.vecvel.dovo.engine.render.core.EngineCapabilities
import com.vecvel.dovo.engine.render.core.EngineEvent
import com.vecvel.dovo.engine.render.core.EngineEventKind
import com.vecvel.dovo.engine.render.core.EngineFailure
import com.vecvel.dovo.engine.render.core.EngineSignal
import com.vecvel.dovo.engine.render.core.EngineSignalKind
import com.vecvel.dovo.engine.render.core.ExportContainer
import com.vecvel.dovo.engine.render.core.ExportJobRecord
import com.vecvel.dovo.engine.render.core.ExportJobStateKind
import com.vecvel.dovo.engine.render.core.ExportPhase
import com.vecvel.dovo.engine.render.core.ExportPreflight
import com.vecvel.dovo.engine.render.core.ExportProgress
import com.vecvel.dovo.engine.render.core.ExportResult
import com.vecvel.dovo.engine.render.core.ExportWarning
import com.vecvel.dovo.engine.render.core.ExtractedSpeechAudio
import com.vecvel.dovo.engine.render.core.FileHandoffOutcome
import com.vecvel.dovo.engine.render.core.FileHandoffResult
import com.vecvel.dovo.engine.render.core.GeneratedAsset
import com.vecvel.dovo.engine.render.core.JobKind
import com.vecvel.dovo.engine.render.core.JobPriority
import com.vecvel.dovo.engine.render.core.JobRequest
import com.vecvel.dovo.engine.render.core.JobResult
import com.vecvel.dovo.engine.render.core.LookSpec
import com.vecvel.dovo.engine.render.core.LoopRange
import com.vecvel.dovo.engine.render.core.MediaCompatibility
import com.vecvel.dovo.engine.render.core.MediaDrop
import com.vecvel.dovo.engine.render.core.MediaKind
import com.vecvel.dovo.engine.render.core.MediaPickKind
import com.vecvel.dovo.engine.render.core.MediaPickRequest
import com.vecvel.dovo.engine.render.core.MediaPickSource
import com.vecvel.dovo.engine.render.core.MediaProbe
import com.vecvel.dovo.engine.render.core.MediaRef
import com.vecvel.dovo.engine.render.core.MediaStat
import com.vecvel.dovo.engine.render.core.MicPermission
import com.vecvel.dovo.engine.render.core.NotificationTexts
import com.vecvel.dovo.engine.render.core.PickOrigin
import com.vecvel.dovo.engine.render.core.PickedMedia
import com.vecvel.dovo.engine.render.core.PlanAck
import com.vecvel.dovo.engine.render.core.PowerState
import com.vecvel.dovo.engine.render.core.PreviewClock
import com.vecvel.dovo.engine.render.core.PreviewConfig
import com.vecvel.dovo.engine.render.core.PreviewEvent
import com.vecvel.dovo.engine.render.core.PreviewEventKind
import com.vecvel.dovo.engine.render.core.PreviewOpened
import com.vecvel.dovo.engine.render.core.PreviewQuality
import com.vecvel.dovo.engine.render.core.ProxyStatus
import com.vecvel.dovo.engine.render.core.RecordedAsset
import com.vecvel.dovo.engine.render.core.RecordingInterruption
import com.vecvel.dovo.engine.render.core.RenderedRangeSpec
import com.vecvel.dovo.engine.render.core.ResolvedMedia
import com.vecvel.dovo.engine.render.core.RgbaColor
import com.vecvel.dovo.engine.render.core.SeekAck
import com.vecvel.dovo.engine.render.core.ThermalLevel
import com.vecvel.dovo.engine.render.core.ThumbPriority
import com.vecvel.dovo.engine.render.core.ThumbnailRequest
import com.vecvel.dovo.engine.render.core.ThumbnailTile
import com.vecvel.dovo.engine.render.core.VideoCodec
import com.vecvel.dovo.engine.render.core.WaveformPeaks
import com.vecvel.dovo.render.pigeon.BackgroundExportKindMsg
import com.vecvel.dovo.render.pigeon.CacheTrimLevelMsg
import com.vecvel.dovo.render.pigeon.CapabilitiesMsg
import com.vecvel.dovo.render.pigeon.ClockMsg
import com.vecvel.dovo.render.pigeon.ColorMsg
import com.vecvel.dovo.render.pigeon.ColorTransferMsg
import com.vecvel.dovo.render.pigeon.CompatibilityMsg
import com.vecvel.dovo.render.pigeon.DetachedHandoffMsg
import com.vecvel.dovo.render.pigeon.DeviceTierMsg
import com.vecvel.dovo.render.pigeon.DropMsg
import com.vecvel.dovo.render.pigeon.EditingModeKindMsg
import com.vecvel.dovo.render.pigeon.EditingModeMsg
import com.vecvel.dovo.render.pigeon.EncodeSettingsMsg
import com.vecvel.dovo.render.pigeon.EngineEventKindMsg
import com.vecvel.dovo.render.pigeon.EngineEventMsg
import com.vecvel.dovo.render.pigeon.ExportContainerMsg
import com.vecvel.dovo.render.pigeon.ExportJobRecordMsg
import com.vecvel.dovo.render.pigeon.ExportJobStateKindMsg
import com.vecvel.dovo.render.pigeon.ExportNotificationTextsMsg
import com.vecvel.dovo.render.pigeon.ExportPhaseMsg
import com.vecvel.dovo.render.pigeon.ExportPreflightMsg
import com.vecvel.dovo.render.pigeon.ExportProgressMsg
import com.vecvel.dovo.render.pigeon.ExportResultMsg
import com.vecvel.dovo.render.pigeon.ExportWarningMsg
import com.vecvel.dovo.render.pigeon.ExtractedSpeechAudioMsg
import com.vecvel.dovo.render.pigeon.FailureMsg
import com.vecvel.dovo.render.pigeon.FileHandoffOutcomeMsg
import com.vecvel.dovo.render.pigeon.FileHandoffResultMsg
import com.vecvel.dovo.render.pigeon.GeneratedAssetMsg
import com.vecvel.dovo.render.pigeon.JobKindMsg
import com.vecvel.dovo.render.pigeon.JobPriorityMsg
import com.vecvel.dovo.render.pigeon.JobRequestMsg
import com.vecvel.dovo.render.pigeon.JobResultMsg
import com.vecvel.dovo.render.pigeon.LookSpecMsg
import com.vecvel.dovo.render.pigeon.LoopMsg
import com.vecvel.dovo.render.pigeon.MediaKindMsg
import com.vecvel.dovo.render.pigeon.MediaPickKindMsg
import com.vecvel.dovo.render.pigeon.MediaPickRequestMsg
import com.vecvel.dovo.render.pigeon.MediaPickSourceMsg
import com.vecvel.dovo.render.pigeon.MediaRefMsg
import com.vecvel.dovo.render.pigeon.MediaStatMsg
import com.vecvel.dovo.render.pigeon.MicPermissionMsg
import com.vecvel.dovo.render.pigeon.PickOriginMsg
import com.vecvel.dovo.render.pigeon.PickedMediaMsg
import com.vecvel.dovo.render.pigeon.PlanAckMsg
import com.vecvel.dovo.render.pigeon.PowerStateMsg
import com.vecvel.dovo.render.pigeon.PreviewConfigMsg
import com.vecvel.dovo.render.pigeon.PreviewEventKindMsg
import com.vecvel.dovo.render.pigeon.PreviewEventMsg
import com.vecvel.dovo.render.pigeon.PreviewOpenedMsg
import com.vecvel.dovo.render.pigeon.PreviewQualityMsg
import com.vecvel.dovo.render.pigeon.ProbeMsg
import com.vecvel.dovo.render.pigeon.ProxyStatusMsg
import com.vecvel.dovo.render.pigeon.RecordedAssetMsg
import com.vecvel.dovo.render.pigeon.RecordingInterruptionMsg
import com.vecvel.dovo.render.pigeon.RenderedRangeMsg
import com.vecvel.dovo.render.pigeon.ResolvedMediaMsg
import com.vecvel.dovo.render.pigeon.SeekAckMsg
import com.vecvel.dovo.render.pigeon.SignalKindMsg
import com.vecvel.dovo.render.pigeon.SignalMsg
import com.vecvel.dovo.render.pigeon.ThermalLevelMsg
import com.vecvel.dovo.render.pigeon.ThumbPriorityMsg
import com.vecvel.dovo.render.pigeon.ThumbnailRequestMsg
import com.vecvel.dovo.render.pigeon.ThumbnailTileMsg
import com.vecvel.dovo.render.pigeon.VideoCodecMsg
import com.vecvel.dovo.render.pigeon.WaveformPeaksMsg

fun BackgroundExportKind.toMsg(): BackgroundExportKindMsg = when (this) {
    BackgroundExportKind.NO_BACKGROUND -> BackgroundExportKindMsg.NO_BACKGROUND
    BackgroundExportKind.PAUSED -> BackgroundExportKindMsg.PAUSED
    BackgroundExportKind.CONTINUED -> BackgroundExportKindMsg.CONTINUED
    BackgroundExportKind.FOREGROUND_SERVICE -> BackgroundExportKindMsg.FOREGROUND_SERVICE
}

fun CacheTrimLevelMsg.toEngine(): CacheTrimLevel = when (this) {
    CacheTrimLevelMsg.MEMORY_PRESSURE -> CacheTrimLevel.MEMORY_PRESSURE
    CacheTrimLevelMsg.BACKGROUND -> CacheTrimLevel.BACKGROUND
    CacheTrimLevelMsg.CLEAR_ALL -> CacheTrimLevel.CLEAR_ALL
}

fun EngineCapabilities.toMsg(): CapabilitiesMsg = CapabilitiesMsg(
    supported = supported,
    unsupportedReason = unsupportedReason,
    tier = tier.toMsg(),
    lowMemoryDevice = lowMemoryDevice,
    h264Encode = h264Encode,
    hevcEncode = hevcEncode,
    hardwareH264 = hardwareH264,
    hardwareHevc = hardwareHevc,
    movContainer = movContainer,
    maxExportWidth = maxExportWidth,
    maxExportHeight = maxExportHeight,
    maxFpsByHeight = maxFpsByHeight,
    maxConcurrentVideoLayers = maxConcurrentVideoLayers,
    maxVisualSequences = maxVisualSequences,
    maxTextureSize = maxTextureSize,
    maxPreviewLongSide = maxPreviewLongSide,
    backgroundKind = backgroundKind.toMsg(),
    backgroundGpu = backgroundGpu,
    voiceRecording = voiceRecording,
    proxiesRecommended = proxiesRecommended,
    holdFrame = holdFrame,
    fpsUpconversion = fpsUpconversion,
    externalDrop = externalDrop,
    minSpeed = minSpeed,
    maxSpeed = maxSpeed,
    maxAudioSpeed = maxAudioSpeed,
    maxLutSize = maxLutSize,
    planVersions = planVersions,
)

fun PreviewClock.toMsg(): ClockMsg = ClockMsg(
    timeUs = timeUs,
    playing = playing,
    rate = rate,
    seq = seq,
)

fun RgbaColor.toMsg(): ColorMsg = ColorMsg(
    red = red,
    green = green,
    blue = blue,
    alpha = alpha,
)

fun ColorTransfer.toMsg(): ColorTransferMsg = when (this) {
    ColorTransfer.SDR -> ColorTransferMsg.SDR
    ColorTransfer.HLG -> ColorTransferMsg.HLG
    ColorTransfer.PQ -> ColorTransferMsg.PQ
}

fun MediaCompatibility.toMsg(): CompatibilityMsg = CompatibilityMsg(
    editable = editable,
    code = code,
    message = message,
)

fun DetachedHandoffMsg.toEngine(): DetachedHandoff = when (this) {
    DetachedHandoffMsg.SAVE_TO_GALLERY -> DetachedHandoff.SAVE_TO_GALLERY
    DetachedHandoffMsg.KEEP_FOR_LATER -> DetachedHandoff.KEEP_FOR_LATER
}

fun DeviceTier.toMsg(): DeviceTierMsg = when (this) {
    DeviceTier.MINIMAL -> DeviceTierMsg.MINIMAL
    DeviceTier.LOW -> DeviceTierMsg.LOW
    DeviceTier.MID -> DeviceTierMsg.MID
    DeviceTier.HIGH -> DeviceTierMsg.HIGH
}

fun MediaDrop.toMsg(): DropMsg = DropMsg(
    items = items.map { it.toMsg() },
    x = x,
    y = y,
)

fun EditingModeKindMsg.toEngine(): EditingModeKind = when (this) {
    EditingModeKindMsg.NORMAL -> EditingModeKind.NORMAL
    EditingModeKindMsg.CROP_SOURCE -> EditingModeKind.CROP_SOURCE
    EditingModeKindMsg.MATTE -> EditingModeKind.MATTE
}

fun EditingModeMsg.toEngine(): EditingMode = EditingMode(
    kind = kind.toEngine(),
    itemId = itemId,
)

fun EncodeSettings.toMsg(): EncodeSettingsMsg = EncodeSettingsMsg(
    container = container.toMsg(),
    codec = codec.toMsg(),
    width = width,
    height = height,
    fps = fps,
    videoBitrate = videoBitrate,
    audioBitrate = audioBitrate,
    audioSampleRate = audioSampleRate,
    audioChannels = audioChannels,
    keyframeIntervalMs = keyframeIntervalMs,
    stripLocation = stripLocation,
)

fun EncodeSettingsMsg.toEngine(): EncodeSettings = EncodeSettings(
    container = container.toEngine(),
    codec = codec.toEngine(),
    width = width,
    height = height,
    fps = fps,
    videoBitrate = videoBitrate,
    audioBitrate = audioBitrate,
    audioSampleRate = audioSampleRate,
    audioChannels = audioChannels,
    keyframeIntervalMs = keyframeIntervalMs,
    stripLocation = stripLocation,
)

fun EngineEventKind.toMsg(): EngineEventKindMsg = when (this) {
    EngineEventKind.CLOCK -> EngineEventKindMsg.CLOCK
    EngineEventKind.PREVIEW -> EngineEventKindMsg.PREVIEW
    EngineEventKind.PROGRESS -> EngineEventKindMsg.PROGRESS
    EngineEventKind.JOB_DONE -> EngineEventKindMsg.JOB_DONE
    EngineEventKind.FAILURE -> EngineEventKindMsg.FAILURE
    EngineEventKind.EXPORT_PROGRESS -> EngineEventKindMsg.EXPORT_PROGRESS
    EngineEventKind.RECORDER_LEVEL -> EngineEventKindMsg.RECORDER_LEVEL
    EngineEventKind.INTERRUPTION -> EngineEventKindMsg.INTERRUPTION
    EngineEventKind.SIGNAL -> EngineEventKindMsg.SIGNAL
    EngineEventKind.DROP -> EngineEventKindMsg.DROP
    EngineEventKind.LEASE_EXPIRING -> EngineEventKindMsg.LEASE_EXPIRING
    EngineEventKind.RECORDING_CHANGED -> EngineEventKindMsg.RECORDING_CHANGED
}

fun EngineEvent.toMsg(): EngineEventMsg = EngineEventMsg(
    kind = kind.toMsg(),
    sessionId = sessionId,
    jobId = jobId,
    clock = clock?.toMsg(),
    previewEvent = previewEvent?.toMsg(),
    progress = progress,
    jobDone = jobDone?.toMsg(),
    failure = failure?.toMsg(),
    exportProgress = exportProgress?.toMsg(),
    recorderLevel = recorderLevel,
    interruption = interruption?.toMsg(),
    signal = signal?.toMsg(),
    drop = drop?.toMsg(),
    recording = recording,
)

fun ExportContainer.toMsg(): ExportContainerMsg = when (this) {
    ExportContainer.MP4 -> ExportContainerMsg.MP4
    ExportContainer.MOV -> ExportContainerMsg.MOV
}

fun ExportContainerMsg.toEngine(): ExportContainer = when (this) {
    ExportContainerMsg.MP4 -> ExportContainer.MP4
    ExportContainerMsg.MOV -> ExportContainer.MOV
}

fun ExportJobRecord.toMsg(): ExportJobRecordMsg = ExportJobRecordMsg(
    jobId = jobId,
    state = state.toMsg(),
    doneFraction = doneFraction,
    result = result?.toMsg(),
    savedToGallery = savedToGallery,
    savedUri = savedUri,
    settings = settings?.toMsg(),
)

fun ExportJobStateKind.toMsg(): ExportJobStateKindMsg = when (this) {
    ExportJobStateKind.RUNNING -> ExportJobStateKindMsg.RUNNING
    ExportJobStateKind.RESUMABLE -> ExportJobStateKindMsg.RESUMABLE
    ExportJobStateKind.INTERRUPTED -> ExportJobStateKindMsg.INTERRUPTED
    ExportJobStateKind.COMPLETED_WHILE_DETACHED -> ExportJobStateKindMsg.COMPLETED_WHILE_DETACHED
}

fun NotificationTexts.toMsg(): ExportNotificationTextsMsg = ExportNotificationTextsMsg(
    exportTitle = exportTitle,
    workTitle = workTitle,
    exporting = exporting,
    exportingProgress = exportingProgress,
    working = working,
    workingProgress = workingProgress,
    cancel = cancel,
    savedToGallery = savedToGallery,
    exportFinished = exportFinished,
    more = more,
    progressChannelName = progressChannelName,
    progressChannelDescription = progressChannelDescription,
    doneChannelName = doneChannelName,
    doneChannelDescription = doneChannelDescription,
)

fun ExportNotificationTextsMsg.toEngine(): NotificationTexts = NotificationTexts(
    exportTitle = exportTitle,
    workTitle = workTitle,
    exporting = exporting,
    exportingProgress = exportingProgress,
    working = working,
    workingProgress = workingProgress,
    cancel = cancel,
    savedToGallery = savedToGallery,
    exportFinished = exportFinished,
    more = more,
    progressChannelName = progressChannelName,
    progressChannelDescription = progressChannelDescription,
    doneChannelName = doneChannelName,
    doneChannelDescription = doneChannelDescription,
)

fun ExportPhase.toMsg(): ExportPhaseMsg = when (this) {
    ExportPhase.PREPARING -> ExportPhaseMsg.PREPARING
    ExportPhase.RENDERING -> ExportPhaseMsg.RENDERING
    ExportPhase.FINISHING -> ExportPhaseMsg.FINISHING
}

fun ExportPreflight.toMsg(): ExportPreflightMsg = ExportPreflightMsg(
    ok = ok,
    maxHeightForPlan = maxHeightForPlan,
    warnings = warnings.map { it.toMsg() },
)

fun ExportProgress.toMsg(): ExportProgressMsg = ExportProgressMsg(
    phase = phase.toMsg(),
    fraction = fraction,
    framesDone = framesDone,
    framesTotal = framesTotal,
    backgrounded = backgrounded,
    pausedInBackground = pausedInBackground,
    warnings = warnings.map { it.toMsg() },
)

fun ExportResult.toMsg(): ExportResultMsg = ExportResultMsg(
    path = path,
    bytes = bytes,
    durationUs = durationUs,
    videoEncoderName = videoEncoderName,
    hardwareEncoder = hardwareEncoder,
)

fun ExportWarning.toMsg(): ExportWarningMsg = ExportWarningMsg(
    code = code,
    message = message,
)

fun ExtractedSpeechAudio.toMsg(): ExtractedSpeechAudioMsg = ExtractedSpeechAudioMsg(
    path = path,
    frames = frames,
    durationUs = durationUs,
    sourceChannels = sourceChannels,
    sourceSampleRate = sourceSampleRate,
    codec = codec,
)

fun EngineFailure.toMsg(): FailureMsg = FailureMsg(
    code = code,
    message = message,
    itemId = itemId,
    mediaFingerprint = mediaFingerprint,
    retryable = retryable,
)

fun FileHandoffOutcome.toMsg(): FileHandoffOutcomeMsg = when (this) {
    FileHandoffOutcome.DONE -> FileHandoffOutcomeMsg.DONE
    FileHandoffOutcome.CANCELLED -> FileHandoffOutcomeMsg.CANCELLED
    FileHandoffOutcome.DENIED -> FileHandoffOutcomeMsg.DENIED
    FileHandoffOutcome.FAILED -> FileHandoffOutcomeMsg.FAILED
}

fun FileHandoffResult.toMsg(): FileHandoffResultMsg = FileHandoffResultMsg(
    outcome = outcome.toMsg(),
    savedUri = savedUri,
)

fun GeneratedAsset.toMsg(): GeneratedAssetMsg = GeneratedAssetMsg(
    path = path,
    sizeBytes = sizeBytes,
    durationUs = durationUs,
)

fun JobKind.toMsg(): JobKindMsg = when (this) {
    JobKind.WAVEFORM -> JobKindMsg.WAVEFORM
    JobKind.PROXY -> JobKindMsg.PROXY
    JobKind.REVERSE -> JobKindMsg.REVERSE
    JobKind.FREEZE -> JobKindMsg.FREEZE
    JobKind.SPEECH_AUDIO -> JobKindMsg.SPEECH_AUDIO
    JobKind.EXPORT -> JobKindMsg.EXPORT
    JobKind.RENDER_PREVIEW -> JobKindMsg.RENDER_PREVIEW
}

fun JobKindMsg.toEngine(): JobKind = when (this) {
    JobKindMsg.WAVEFORM -> JobKind.WAVEFORM
    JobKindMsg.PROXY -> JobKind.PROXY
    JobKindMsg.REVERSE -> JobKind.REVERSE
    JobKindMsg.FREEZE -> JobKind.FREEZE
    JobKindMsg.SPEECH_AUDIO -> JobKind.SPEECH_AUDIO
    JobKindMsg.EXPORT -> JobKind.EXPORT
    JobKindMsg.RENDER_PREVIEW -> JobKind.RENDER_PREVIEW
}

fun JobPriorityMsg.toEngine(): JobPriority = when (this) {
    JobPriorityMsg.INTERACTIVE -> JobPriority.INTERACTIVE
    JobPriorityMsg.NORMAL -> JobPriority.NORMAL
    JobPriorityMsg.BACKGROUND -> JobPriority.BACKGROUND
}

fun JobRequestMsg.toEngine(): JobRequest = JobRequest(
    kind = kind.toEngine(),
    media = media.toEngine(),
    priority = priority.toEngine(),
    audioStream = audioStream,
    sourceStartUs = sourceStartUs,
    sourceEndUs = sourceEndUs,
    sourceTimeUs = sourceTimeUs,
    outputPath = outputPath,
    plan = plan,
)

fun JobResult.toMsg(): JobResultMsg = JobResultMsg(
    kind = kind.toMsg(),
    asset = asset?.toMsg(),
    peaks = peaks?.toMsg(),
    speech = speech?.toMsg(),
    exportResult = exportResult?.toMsg(),
)

fun LookSpecMsg.toEngine(): LookSpec = LookSpec(
    id = id,
    lutUri = lutUri,
    lutSize = lutSize,
    intensity = intensity,
)

fun LoopMsg.toEngine(): LoopRange = LoopRange(
    startUs = startUs,
    endUs = endUs,
)

fun MediaKind.toMsg(): MediaKindMsg = when (this) {
    MediaKind.VIDEO -> MediaKindMsg.VIDEO
    MediaKind.AUDIO -> MediaKindMsg.AUDIO
    MediaKind.IMAGE -> MediaKindMsg.IMAGE
}

fun MediaPickKindMsg.toEngine(): MediaPickKind = when (this) {
    MediaPickKindMsg.VIDEO -> MediaPickKind.VIDEO
    MediaPickKindMsg.AUDIO -> MediaPickKind.AUDIO
    MediaPickKindMsg.IMAGE -> MediaPickKind.IMAGE
    MediaPickKindMsg.LUT -> MediaPickKind.LUT
    MediaPickKindMsg.SUBTITLE -> MediaPickKind.SUBTITLE
    MediaPickKindMsg.FONT -> MediaPickKind.FONT
}

fun MediaPickRequestMsg.toEngine(): MediaPickRequest = MediaPickRequest(
    source = source.toEngine(),
    kinds = kinds.map { it.toEngine() },
    multiple = multiple,
)

fun MediaPickSourceMsg.toEngine(): MediaPickSource = when (this) {
    MediaPickSourceMsg.PHOTOS -> MediaPickSource.PHOTOS
    MediaPickSourceMsg.FILES -> MediaPickSource.FILES
}

fun MediaRefMsg.toEngine(): MediaRef = MediaRef(
    uri = uri,
    bookmark = bookmark,
)

fun MediaStat.toMsg(): MediaStatMsg = MediaStatMsg(
    sizeBytes = sizeBytes,
    modifiedMs = modifiedMs,
)

fun MicPermission.toMsg(): MicPermissionMsg = when (this) {
    MicPermission.UNDETERMINED -> MicPermissionMsg.UNDETERMINED
    MicPermission.GRANTED -> MicPermissionMsg.GRANTED
    MicPermission.DENIED -> MicPermissionMsg.DENIED
    MicPermission.PERMANENTLY_DENIED -> MicPermissionMsg.PERMANENTLY_DENIED
}

fun PickOrigin.toMsg(): PickOriginMsg = when (this) {
    PickOrigin.PHOTOS -> PickOriginMsg.PHOTOS
    PickOrigin.FILES -> PickOriginMsg.FILES
    PickOrigin.DROP -> PickOriginMsg.DROP
}

fun PickedMedia.toMsg(): PickedMediaMsg = PickedMediaMsg(
    uri = uri,
    displayName = displayName,
    origin = origin.toMsg(),
    isTemporaryCopy = isTemporaryCopy,
    bookmark = bookmark,
    sizeBytes = sizeBytes,
)

fun PlanAck.toMsg(): PlanAckMsg = PlanAckMsg(
    rev = rev,
    structural = structural,
    applyMs = applyMs,
)

fun PowerState.toMsg(): PowerStateMsg = PowerStateMsg(
    charging = charging,
    lowPowerMode = lowPowerMode,
)

fun PreviewConfigMsg.toEngine(): PreviewConfig = PreviewConfig(
    canvasWidth = canvasWidth,
    canvasHeight = canvasHeight,
    fps = fps,
    quality = quality.toEngine(),
    useProxies = useProxies,
)

fun PreviewEventKind.toMsg(): PreviewEventKindMsg = when (this) {
    PreviewEventKind.FIRST_FRAME -> PreviewEventKindMsg.FIRST_FRAME
    PreviewEventKind.FRAME_SIZE -> PreviewEventKindMsg.FRAME_SIZE
    PreviewEventKind.STALLED -> PreviewEventKindMsg.STALLED
    PreviewEventKind.RECOVERED -> PreviewEventKindMsg.RECOVERED
    PreviewEventKind.DEGRADED -> PreviewEventKindMsg.DEGRADED
    PreviewEventKind.SURFACE_LOST -> PreviewEventKindMsg.SURFACE_LOST
    PreviewEventKind.FAILED -> PreviewEventKindMsg.FAILED
}

fun PreviewEvent.toMsg(): PreviewEventMsg = PreviewEventMsg(
    kind = kind.toMsg(),
    quality = quality?.toMsg(),
    width = width,
    height = height,
    failure = failure?.toMsg(),
)

fun PreviewOpened.toMsg(): PreviewOpenedMsg = PreviewOpenedMsg(
    sessionId = sessionId,
    textureId = textureId,
)

fun PreviewQuality.toMsg(): PreviewQualityMsg = when (this) {
    PreviewQuality.AUTO -> PreviewQualityMsg.AUTO
    PreviewQuality.FULL -> PreviewQualityMsg.FULL
    PreviewQuality.HALF -> PreviewQualityMsg.HALF
    PreviewQuality.QUARTER -> PreviewQualityMsg.QUARTER
}

fun PreviewQualityMsg.toEngine(): PreviewQuality = when (this) {
    PreviewQualityMsg.AUTO -> PreviewQuality.AUTO
    PreviewQualityMsg.FULL -> PreviewQuality.FULL
    PreviewQualityMsg.HALF -> PreviewQuality.HALF
    PreviewQualityMsg.QUARTER -> PreviewQuality.QUARTER
}

fun MediaProbe.toMsg(): ProbeMsg = ProbeMsg(
    kind = kind.toMsg(),
    durationUs = durationUs,
    hasVideo = hasVideo,
    hasAudio = hasAudio,
    width = width,
    height = height,
    rotation = rotation,
    nominalFrameRate = nominalFrameRate,
    nominalFps = nominalFps,
    variableFrameRate = variableFrameRate,
    container = container,
    videoCodec = videoCodec,
    audioCodec = audioCodec,
    audioStreams = audioStreams,
    channels = channels,
    sampleRate = sampleRate,
    bitDepth = bitDepth,
    transfer = transfer.toMsg(),
    sizeBytes = sizeBytes,
    editable = editable,
    issues = issues,
)

fun ProxyStatus.toMsg(): ProxyStatusMsg = when (this) {
    ProxyStatus.NO_PROXY -> ProxyStatusMsg.NO_PROXY
    ProxyStatus.QUEUED -> ProxyStatusMsg.QUEUED
    ProxyStatus.RUNNING -> ProxyStatusMsg.RUNNING
    ProxyStatus.READY -> ProxyStatusMsg.READY
    ProxyStatus.FAILED -> ProxyStatusMsg.FAILED
}

fun RecordedAsset.toMsg(): RecordedAssetMsg = RecordedAssetMsg(
    path = path,
    durationUs = durationUs,
    startLatencyUs = startLatencyUs,
)

fun RecordingInterruption.toMsg(): RecordingInterruptionMsg = when (this) {
    RecordingInterruption.INTERRUPTED -> RecordingInterruptionMsg.INTERRUPTED
    RecordingInterruption.ROUTE_CHANGED -> RecordingInterruptionMsg.ROUTE_CHANGED
    RecordingInterruption.DEVICE_REMOVED -> RecordingInterruptionMsg.DEVICE_REMOVED
}

fun RenderedRangeMsg.toEngine(): RenderedRangeSpec = RenderedRangeSpec(
    startUs = startUs,
    endUs = endUs,
    uri = uri,
    hash = hash,
)

fun ResolvedMediaMsg.toEngine(): ResolvedMedia = ResolvedMedia(
    uri = uri,
    fingerprint = fingerprint,
    bookmark = bookmark,
    isProxy = isProxy,
)

fun SeekAck.toMsg(): SeekAckMsg = SeekAckMsg(
    requestedUs = requestedUs,
    displayedFrameTimeUs = displayedFrameTimeUs,
    displayedFrame = displayedFrame,
    seq = seq,
)

fun EngineSignalKind.toMsg(): SignalKindMsg = when (this) {
    EngineSignalKind.MEMORY_WARNING -> SignalKindMsg.MEMORY_WARNING
    EngineSignalKind.THERMAL -> SignalKindMsg.THERMAL
    EngineSignalKind.POWER_STATE_CHANGED -> SignalKindMsg.POWER_STATE_CHANGED
}

fun EngineSignal.toMsg(): SignalMsg = SignalMsg(
    kind = kind.toMsg(),
    thermalLevel = thermalLevel?.toMsg(),
    powerState = powerState?.toMsg(),
)

fun ThermalLevel.toMsg(): ThermalLevelMsg = when (this) {
    ThermalLevel.NOMINAL -> ThermalLevelMsg.NOMINAL
    ThermalLevel.FAIR -> ThermalLevelMsg.FAIR
    ThermalLevel.SERIOUS -> ThermalLevelMsg.SERIOUS
    ThermalLevel.CRITICAL -> ThermalLevelMsg.CRITICAL
}

fun ThumbPriorityMsg.toEngine(): ThumbPriority = when (this) {
    ThumbPriorityMsg.VISIBLE -> ThumbPriority.VISIBLE
    ThumbPriorityMsg.PREFETCH -> ThumbPriority.PREFETCH
    ThumbPriorityMsg.BACKGROUND -> ThumbPriority.BACKGROUND
}

fun ThumbnailRequestMsg.toEngine(): ThumbnailRequest = ThumbnailRequest(
    media = media.toEngine(),
    intervalMs = intervalMs,
    tileIndex = tileIndex,
    heightPx = heightPx,
    framesPerTile = framesPerTile,
    proxy = proxy,
)

fun ThumbnailTile.toMsg(): ThumbnailTileMsg = ThumbnailTileMsg(
    encoded = encoded,
    frames = frames,
    frameWidthPx = frameWidthPx,
)

fun VideoCodec.toMsg(): VideoCodecMsg = when (this) {
    VideoCodec.H264 -> VideoCodecMsg.H264
    VideoCodec.HEVC -> VideoCodecMsg.HEVC
}

fun VideoCodecMsg.toEngine(): VideoCodec = when (this) {
    VideoCodecMsg.H264 -> VideoCodec.H264
    VideoCodecMsg.HEVC -> VideoCodec.HEVC
}

fun WaveformPeaks.toMsg(): WaveformPeaksMsg = WaveformPeaksMsg(
    minMax = minMax,
    durationUs = durationUs,
    pairsPerSecond = pairsPerSecond,
)
