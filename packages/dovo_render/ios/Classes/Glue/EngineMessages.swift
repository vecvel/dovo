// Converts between the render API's Pigeon messages and the media engine's own values
// (DovoMediaEngine's EngineValues.swift): requests on the way in, replies and events on the way out.

import DovoMediaEngine
import Flutter

extension BackgroundExportKindMsg {
    init(_ v: BackgroundExportKind) {
        switch v {
        case .noBackground: self = .noBackground
        case .paused: self = .paused
        case .continued: self = .continued
        case .foregroundService: self = .foregroundService
        }
    }
}

extension CacheTrimLevel {
    init(_ m: CacheTrimLevelMsg) {
        switch m {
        case .memoryPressure: self = .memoryPressure
        case .background: self = .background
        case .clearAll: self = .clearAll
        }
    }
}

extension CapabilitiesMsg {
    init(_ v: EngineCapabilities) {
        self.init(supported: v.supported, unsupportedReason: v.unsupportedReason, tier: DeviceTierMsg(v.tier), lowMemoryDevice: v.lowMemoryDevice, h264Encode: v.h264Encode, hevcEncode: v.hevcEncode, hardwareH264: v.hardwareH264, hardwareHevc: v.hardwareHevc, movContainer: v.movContainer, maxExportWidth: v.maxExportWidth, maxExportHeight: v.maxExportHeight, maxFpsByHeight: v.maxFpsByHeight, maxConcurrentVideoLayers: v.maxConcurrentVideoLayers, maxVisualSequences: v.maxVisualSequences, maxTextureSize: v.maxTextureSize, maxPreviewLongSide: v.maxPreviewLongSide, backgroundKind: BackgroundExportKindMsg(v.backgroundKind), backgroundGpu: v.backgroundGpu, voiceRecording: v.voiceRecording, proxiesRecommended: v.proxiesRecommended, holdFrame: v.holdFrame, fpsUpconversion: v.fpsUpconversion, externalDrop: v.externalDrop, minSpeed: v.minSpeed, maxSpeed: v.maxSpeed, maxAudioSpeed: v.maxAudioSpeed, maxLutSize: v.maxLutSize, planVersions: v.planVersions)
    }
}

extension ClockMsg {
    init(_ v: PreviewClock) {
        self.init(timeUs: v.timeUs, playing: v.playing, rate: v.rate, seq: v.seq)
    }
}

extension ColorMsg {
    init(_ v: RgbaColor) {
        self.init(red: v.red, green: v.green, blue: v.blue, alpha: v.alpha)
    }
}

extension ColorTransferMsg {
    init(_ v: ColorTransfer) {
        switch v {
        case .sdr: self = .sdr
        case .hlg: self = .hlg
        case .pq: self = .pq
        }
    }
}

extension CompatibilityMsg {
    init(_ v: MediaCompatibility) {
        self.init(editable: v.editable, code: v.code, message: v.message)
    }
}

extension DetachedHandoff {
    init(_ m: DetachedHandoffMsg) {
        switch m {
        case .saveToGallery: self = .saveToGallery
        case .keepForLater: self = .keepForLater
        }
    }
}

extension DeviceTierMsg {
    init(_ v: DeviceTier) {
        switch v {
        case .minimal: self = .minimal
        case .low: self = .low
        case .mid: self = .mid
        case .high: self = .high
        }
    }
}

extension DropMsg {
    init(_ v: MediaDrop) {
        self.init(items: v.items.map(PickedMediaMsg.init), x: v.x, y: v.y)
    }
}

extension EditingModeKind {
    init(_ m: EditingModeKindMsg) {
        switch m {
        case .normal: self = .normal
        case .cropSource: self = .cropSource
        case .matte: self = .matte
        }
    }
}

extension EditingMode {
    init(_ m: EditingModeMsg) {
        self.init(kind: EditingModeKind(m.kind), itemId: m.itemId)
    }
}

extension EncodeSettings {
    init(_ m: EncodeSettingsMsg) {
        self.init(container: ExportContainer(m.container), codec: VideoCodec(m.codec), width: m.width, height: m.height, fps: m.fps, videoBitrate: m.videoBitrate, audioBitrate: m.audioBitrate, audioSampleRate: m.audioSampleRate, audioChannels: m.audioChannels, keyframeIntervalMs: m.keyframeIntervalMs, stripLocation: m.stripLocation)
    }
}

extension EncodeSettingsMsg {
    init(_ v: EncodeSettings) {
        self.init(container: ExportContainerMsg(v.container), codec: VideoCodecMsg(v.codec), width: v.width, height: v.height, fps: v.fps, videoBitrate: v.videoBitrate, audioBitrate: v.audioBitrate, audioSampleRate: v.audioSampleRate, audioChannels: v.audioChannels, keyframeIntervalMs: v.keyframeIntervalMs, stripLocation: v.stripLocation)
    }
}

extension EngineEventKindMsg {
    init(_ v: EngineEventKind) {
        switch v {
        case .clock: self = .clock
        case .preview: self = .preview
        case .progress: self = .progress
        case .jobDone: self = .jobDone
        case .failure: self = .failure
        case .exportProgress: self = .exportProgress
        case .recorderLevel: self = .recorderLevel
        case .interruption: self = .interruption
        case .signal: self = .signal
        case .drop: self = .drop
        case .leaseExpiring: self = .leaseExpiring
        case .recordingChanged: self = .recordingChanged
        }
    }
}

extension EngineEventMsg {
    init(_ v: EngineEvent) {
        self.init(kind: EngineEventKindMsg(v.kind), sessionId: v.sessionId, jobId: v.jobId, clock: v.clock.map(ClockMsg.init), previewEvent: v.previewEvent.map(PreviewEventMsg.init), progress: v.progress, jobDone: v.jobDone.map(JobResultMsg.init), failure: v.failure.map(FailureMsg.init), exportProgress: v.exportProgress.map(ExportProgressMsg.init), recorderLevel: v.recorderLevel, interruption: v.interruption.map(RecordingInterruptionMsg.init), signal: v.signal.map(SignalMsg.init), drop: v.drop.map(DropMsg.init), recording: v.recording)
    }
}

extension ExportContainer {
    init(_ m: ExportContainerMsg) {
        switch m {
        case .mp4: self = .mp4
        case .mov: self = .mov
        }
    }
}

extension ExportContainerMsg {
    init(_ v: ExportContainer) {
        switch v {
        case .mp4: self = .mp4
        case .mov: self = .mov
        }
    }
}

extension ExportJobRecordMsg {
    init(_ v: ExportJobRecord) {
        self.init(jobId: v.jobId, state: ExportJobStateKindMsg(v.state), doneFraction: v.doneFraction, result: v.result.map(ExportResultMsg.init), savedToGallery: v.savedToGallery, savedUri: v.savedUri, settings: v.settings.map(EncodeSettingsMsg.init))
    }
}

extension ExportJobStateKindMsg {
    init(_ v: ExportJobStateKind) {
        switch v {
        case .running: self = .running
        case .resumable: self = .resumable
        case .interrupted: self = .interrupted
        case .completedWhileDetached: self = .completedWhileDetached
        }
    }
}

extension ExportPhaseMsg {
    init(_ v: ExportPhase) {
        switch v {
        case .preparing: self = .preparing
        case .rendering: self = .rendering
        case .finishing: self = .finishing
        }
    }
}

extension ExportPreflightMsg {
    init(_ v: ExportPreflight) {
        self.init(ok: v.ok, maxHeightForPlan: v.maxHeightForPlan, warnings: v.warnings.map(ExportWarningMsg.init))
    }
}

extension ExportProgressMsg {
    init(_ v: ExportProgress) {
        self.init(phase: ExportPhaseMsg(v.phase), fraction: v.fraction, framesDone: v.framesDone, framesTotal: v.framesTotal, backgrounded: v.backgrounded, pausedInBackground: v.pausedInBackground, warnings: v.warnings.map(ExportWarningMsg.init))
    }
}

extension ExportResultMsg {
    init(_ v: ExportResult) {
        self.init(path: v.path, bytes: v.bytes, durationUs: v.durationUs, videoEncoderName: v.videoEncoderName, hardwareEncoder: v.hardwareEncoder)
    }
}

extension ExportWarningMsg {
    init(_ v: ExportWarning) {
        self.init(code: v.code, message: v.message)
    }
}

extension ExtractedSpeechAudioMsg {
    init(_ v: ExtractedSpeechAudio) {
        self.init(path: v.path, frames: v.frames, durationUs: v.durationUs, sourceChannels: v.sourceChannels, sourceSampleRate: v.sourceSampleRate, codec: v.codec)
    }
}

extension FailureMsg {
    init(_ v: EngineFailure) {
        self.init(code: v.code, message: v.message, itemId: v.itemId, mediaFingerprint: v.mediaFingerprint, retryable: v.retryable)
    }
}

extension FileHandoffOutcomeMsg {
    init(_ v: FileHandoffOutcome) {
        switch v {
        case .done: self = .done
        case .cancelled: self = .cancelled
        case .denied: self = .denied
        case .failed: self = .failed
        }
    }
}

extension FileHandoffResultMsg {
    init(_ v: FileHandoffResult) {
        self.init(outcome: FileHandoffOutcomeMsg(v.outcome), savedUri: v.savedUri)
    }
}

extension GeneratedAssetMsg {
    init(_ v: GeneratedAsset) {
        self.init(path: v.path, sizeBytes: v.sizeBytes, durationUs: v.durationUs)
    }
}

extension JobKind {
    init(_ m: JobKindMsg) {
        switch m {
        case .waveform: self = .waveform
        case .proxy: self = .proxy
        case .reverse: self = .reverse
        case .freeze: self = .freeze
        case .speechAudio: self = .speechAudio
        case .export: self = .export
        case .renderPreview: self = .renderPreview
        }
    }
}

extension JobKindMsg {
    init(_ v: JobKind) {
        switch v {
        case .waveform: self = .waveform
        case .proxy: self = .proxy
        case .reverse: self = .reverse
        case .freeze: self = .freeze
        case .speechAudio: self = .speechAudio
        case .export: self = .export
        case .renderPreview: self = .renderPreview
        }
    }
}

extension JobPriority {
    init(_ m: JobPriorityMsg) {
        switch m {
        case .interactive: self = .interactive
        case .normal: self = .normal
        case .background: self = .background
        }
    }
}

extension JobRequest {
    init(_ m: JobRequestMsg) {
        self.init(kind: JobKind(m.kind), media: ResolvedMedia(m.media), priority: JobPriority(m.priority), audioStream: m.audioStream, sourceStartUs: m.sourceStartUs, sourceEndUs: m.sourceEndUs, sourceTimeUs: m.sourceTimeUs, outputPath: m.outputPath, plan: m.plan?.data)
    }
}

extension JobResultMsg {
    init(_ v: JobResult) {
        self.init(kind: JobKindMsg(v.kind), asset: v.asset.map(GeneratedAssetMsg.init), peaks: v.peaks.map(WaveformPeaksMsg.init), speech: v.speech.map(ExtractedSpeechAudioMsg.init), exportResult: v.exportResult.map(ExportResultMsg.init))
    }
}

extension LookSpec {
    init(_ m: LookSpecMsg) {
        self.init(id: m.id, lutUri: m.lutUri, lutSize: m.lutSize, intensity: m.intensity)
    }
}

extension LoopRange {
    init(_ m: LoopMsg) {
        self.init(startUs: m.startUs, endUs: m.endUs)
    }
}

extension MediaKindMsg {
    init(_ v: MediaKind) {
        switch v {
        case .video: self = .video
        case .audio: self = .audio
        case .image: self = .image
        }
    }
}

extension MediaPickKind {
    init(_ m: MediaPickKindMsg) {
        switch m {
        case .video: self = .video
        case .audio: self = .audio
        case .image: self = .image
        case .lut: self = .lut
        case .subtitle: self = .subtitle
        case .font: self = .font
        }
    }
}

extension MediaPickRequest {
    init(_ m: MediaPickRequestMsg) {
        self.init(source: MediaPickSource(m.source), kinds: m.kinds.map(MediaPickKind.init), multiple: m.multiple)
    }
}

extension MediaPickSource {
    init(_ m: MediaPickSourceMsg) {
        switch m {
        case .photos: self = .photos
        case .files: self = .files
        }
    }
}

extension MediaRef {
    init(_ m: MediaRefMsg) {
        self.init(uri: m.uri, bookmark: m.bookmark?.data)
    }
}

extension MediaStatMsg {
    init(_ v: MediaStat) {
        self.init(sizeBytes: v.sizeBytes, modifiedMs: v.modifiedMs)
    }
}

extension MicPermissionMsg {
    init(_ v: MicPermission) {
        switch v {
        case .undetermined: self = .undetermined
        case .granted: self = .granted
        case .denied: self = .denied
        case .permanentlyDenied: self = .permanentlyDenied
        }
    }
}

extension PickOriginMsg {
    init(_ v: PickOrigin) {
        switch v {
        case .photos: self = .photos
        case .files: self = .files
        case .drop: self = .drop
        }
    }
}

extension PickedMediaMsg {
    init(_ v: PickedMedia) {
        self.init(uri: v.uri, displayName: v.displayName, origin: PickOriginMsg(v.origin), isTemporaryCopy: v.isTemporaryCopy, bookmark: v.bookmark.map { FlutterStandardTypedData(bytes: $0) }, sizeBytes: v.sizeBytes)
    }
}

extension PlanAckMsg {
    init(_ v: PlanAck) {
        self.init(rev: v.rev, structural: v.structural, applyMs: v.applyMs)
    }
}

extension PowerStateMsg {
    init(_ v: PowerState) {
        self.init(charging: v.charging, lowPowerMode: v.lowPowerMode)
    }
}

extension PreviewConfig {
    init(_ m: PreviewConfigMsg) {
        self.init(canvasWidth: m.canvasWidth, canvasHeight: m.canvasHeight, fps: m.fps, quality: PreviewQuality(m.quality), useProxies: m.useProxies)
    }
}

extension PreviewEventKindMsg {
    init(_ v: PreviewEventKind) {
        switch v {
        case .firstFrame: self = .firstFrame
        case .frameSize: self = .frameSize
        case .stalled: self = .stalled
        case .recovered: self = .recovered
        case .degraded: self = .degraded
        case .surfaceLost: self = .surfaceLost
        case .failed: self = .failed
        }
    }
}

extension PreviewEventMsg {
    init(_ v: PreviewEvent) {
        self.init(kind: PreviewEventKindMsg(v.kind), quality: v.quality.map(PreviewQualityMsg.init), width: v.width, height: v.height, failure: v.failure.map(FailureMsg.init))
    }
}

extension PreviewOpenedMsg {
    init(_ v: PreviewOpened) {
        self.init(sessionId: v.sessionId, textureId: v.textureId)
    }
}

extension PreviewQuality {
    init(_ m: PreviewQualityMsg) {
        switch m {
        case .auto: self = .auto
        case .full: self = .full
        case .half: self = .half
        case .quarter: self = .quarter
        }
    }
}

extension PreviewQualityMsg {
    init(_ v: PreviewQuality) {
        switch v {
        case .auto: self = .auto
        case .full: self = .full
        case .half: self = .half
        case .quarter: self = .quarter
        }
    }
}

extension ProbeMsg {
    init(_ v: MediaProbe) {
        self.init(kind: MediaKindMsg(v.kind), durationUs: v.durationUs, hasVideo: v.hasVideo, hasAudio: v.hasAudio, width: v.width, height: v.height, rotation: v.rotation, nominalFrameRate: v.nominalFrameRate, nominalFps: v.nominalFps, variableFrameRate: v.variableFrameRate, container: v.container, videoCodec: v.videoCodec, audioCodec: v.audioCodec, audioStreams: v.audioStreams, channels: v.channels, sampleRate: v.sampleRate, bitDepth: v.bitDepth, transfer: ColorTransferMsg(v.transfer), sizeBytes: v.sizeBytes, editable: v.editable, issues: v.issues)
    }
}

extension ProxyStatusMsg {
    init(_ v: ProxyStatus) {
        switch v {
        case .noProxy: self = .noProxy
        case .queued: self = .queued
        case .running: self = .running
        case .ready: self = .ready
        case .failed: self = .failed
        }
    }
}

extension RecordedAssetMsg {
    init(_ v: RecordedAsset) {
        self.init(path: v.path, durationUs: v.durationUs, startLatencyUs: v.startLatencyUs)
    }
}

extension RecordingInterruptionMsg {
    init(_ v: RecordingInterruption) {
        switch v {
        case .interrupted: self = .interrupted
        case .routeChanged: self = .routeChanged
        case .deviceRemoved: self = .deviceRemoved
        }
    }
}

extension RenderedRangeSpec {
    init(_ m: RenderedRangeMsg) {
        self.init(startUs: m.startUs, endUs: m.endUs, uri: m.uri, hash: m.hash)
    }
}

extension ResolvedBookmarkMsg {
    init(_ v: ResolvedBookmark) {
        self.init(uri: v.uri, stale: v.stale, refreshedBookmark: v.refreshedBookmark.map { FlutterStandardTypedData(bytes: $0) })
    }
}

extension ResolvedMedia {
    init(_ m: ResolvedMediaMsg) {
        self.init(uri: m.uri, fingerprint: m.fingerprint, bookmark: m.bookmark?.data, isProxy: m.isProxy)
    }
}

extension SeekAckMsg {
    init(_ v: SeekAck) {
        self.init(requestedUs: v.requestedUs, displayedFrameTimeUs: v.displayedFrameTimeUs, displayedFrame: v.displayedFrame, seq: v.seq)
    }
}

extension SignalKindMsg {
    init(_ v: EngineSignalKind) {
        switch v {
        case .memoryWarning: self = .memoryWarning
        case .thermal: self = .thermal
        case .powerStateChanged: self = .powerStateChanged
        }
    }
}

extension SignalMsg {
    init(_ v: EngineSignal) {
        self.init(kind: SignalKindMsg(v.kind), thermalLevel: v.thermalLevel.map(ThermalLevelMsg.init), powerState: v.powerState.map(PowerStateMsg.init))
    }
}

extension ThermalLevelMsg {
    init(_ v: ThermalLevel) {
        switch v {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        }
    }
}

extension ThumbPriority {
    init(_ m: ThumbPriorityMsg) {
        switch m {
        case .visible: self = .visible
        case .prefetch: self = .prefetch
        case .background: self = .background
        }
    }
}

extension ThumbnailRequest {
    init(_ m: ThumbnailRequestMsg) {
        self.init(media: ResolvedMedia(m.media), intervalMs: m.intervalMs, tileIndex: m.tileIndex, heightPx: m.heightPx, framesPerTile: m.framesPerTile, proxy: m.proxy)
    }
}

extension ThumbnailTileMsg {
    init(_ v: ThumbnailTile) {
        self.init(encoded: FlutterStandardTypedData(bytes: v.encoded), frames: v.frames, frameWidthPx: v.frameWidthPx)
    }
}

extension VideoCodec {
    init(_ m: VideoCodecMsg) {
        switch m {
        case .h264: self = .h264
        case .hevc: self = .hevc
        }
    }
}

extension VideoCodecMsg {
    init(_ v: VideoCodec) {
        switch v {
        case .h264: self = .h264
        case .hevc: self = .hevc
        }
    }
}

extension WaveformPeaksMsg {
    init(_ v: WaveformPeaks) {
        self.init(minMax: FlutterStandardTypedData(bytes: v.minMax), durationUs: v.durationUs, pairsPerSecond: v.pairsPerSecond)
    }
}
