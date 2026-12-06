// The plain values of the render API: the requests, replies and events the engine's services take
// and give. A host converts its own messages to and from them (dovo_render's Flutter glue:
// EngineMessages.swift). Field names and enum cases match the render API's message schema.

import Foundation

public enum BackgroundExportKind: Int, CaseIterable {
    case noBackground = 0
    case paused = 1
    case continued = 2
    case foregroundService = 3
}

public enum CacheTrimLevel: Int, CaseIterable {
    case memoryPressure = 0
    case background = 1
    case clearAll = 2
}

public enum ColorTransfer: Int, CaseIterable {
    case sdr = 0
    case hlg = 1
    case pq = 2
}

public enum DetachedHandoff: Int, CaseIterable {
    case saveToGallery = 0
    case keepForLater = 1
}

public enum DeviceTier: Int, CaseIterable {
    case minimal = 0
    case low = 1
    case mid = 2
    case high = 3
}

public enum EditingModeKind: Int, CaseIterable {
    case normal = 0
    case cropSource = 1
    case matte = 2
}

public enum EngineEventKind: Int, CaseIterable {
    case clock = 0
    case preview = 1
    case progress = 2
    case jobDone = 3
    case failure = 4
    case exportProgress = 5
    case recorderLevel = 6
    case interruption = 7
    case signal = 8
    case drop = 9
    case leaseExpiring = 10
    case recordingChanged = 11
}

public enum ExportContainer: Int, CaseIterable {
    case mp4 = 0
    case mov = 1
}

public enum ExportJobStateKind: Int, CaseIterable {
    case running = 0
    case resumable = 1
    case interrupted = 2
    case completedWhileDetached = 3
}

public enum ExportPhase: Int, CaseIterable {
    case preparing = 0
    case rendering = 1
    case finishing = 2
}

public enum FileHandoffOutcome: Int, CaseIterable {
    case done = 0
    case cancelled = 1
    case denied = 2
    case failed = 3
}

public enum JobKind: Int, CaseIterable {
    case waveform = 0
    case proxy = 1
    case reverse = 2
    case freeze = 3
    case speechAudio = 4
    case export = 5
    case renderPreview = 6
}

public enum JobPriority: Int, CaseIterable {
    case interactive = 0
    case normal = 1
    case background = 2
}

public enum MediaKind: Int, CaseIterable {
    case video = 0
    case audio = 1
    case image = 2
}

public enum MediaPickKind: Int, CaseIterable {
    case video = 0
    case audio = 1
    case image = 2
    case lut = 3
    case subtitle = 4
    case font = 5
}

public enum MediaPickSource: Int, CaseIterable {
    case photos = 0
    case files = 1
}

public enum MicPermission: Int, CaseIterable {
    case undetermined = 0
    case granted = 1
    case denied = 2
    case permanentlyDenied = 3
}

public enum PickOrigin: Int, CaseIterable {
    case photos = 0
    case files = 1
    case drop = 2
}

public enum PreviewEventKind: Int, CaseIterable {
    case firstFrame = 0
    case frameSize = 1
    case stalled = 2
    case recovered = 3
    case degraded = 4
    case surfaceLost = 5
    case failed = 6
}

public enum PreviewQuality: Int, CaseIterable {
    case auto = 0
    case full = 1
    case half = 2
    case quarter = 3
}

public enum ProxyStatus: Int, CaseIterable {
    case noProxy = 0
    case queued = 1
    case running = 2
    case ready = 3
    case failed = 4
}

public enum RecordingInterruption: Int, CaseIterable {
    case interrupted = 0
    case routeChanged = 1
    case deviceRemoved = 2
}

public enum EngineSignalKind: Int, CaseIterable {
    case memoryWarning = 0
    case thermal = 1
    case powerStateChanged = 2
}

public enum ThermalLevel: Int, CaseIterable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3
}

public enum ThumbPriority: Int, CaseIterable {
    case visible = 0
    case prefetch = 1
    case background = 2
}

public enum VideoCodec: Int, CaseIterable {
    case h264 = 0
    case hevc = 1
}

public struct EngineCapabilities: Hashable {
    public var supported: Bool
    public var unsupportedReason: String?
    public var tier: DeviceTier
    public var lowMemoryDevice: Bool
    public var h264Encode: Bool
    public var hevcEncode: Bool
    public var hardwareH264: Bool
    public var hardwareHevc: Bool
    public var movContainer: Bool
    public var maxExportWidth: Int64
    public var maxExportHeight: Int64
    public var maxFpsByHeight: [Int64: Int64]
    public var maxConcurrentVideoLayers: Int64
    public var maxVisualSequences: Int64
    public var maxTextureSize: Int64
    public var maxPreviewLongSide: Int64
    public var backgroundKind: BackgroundExportKind
    public var backgroundGpu: Bool
    public var voiceRecording: Bool
    public var proxiesRecommended: Bool
    public var holdFrame: Bool
    public var fpsUpconversion: Bool
    public var externalDrop: Bool
    public var minSpeed: Double
    public var maxSpeed: Double
    public var maxAudioSpeed: Double
    public var maxLutSize: Int64
    public var planVersions: [Int64]

    public init(supported: Bool, unsupportedReason: String? = nil, tier: DeviceTier, lowMemoryDevice: Bool, h264Encode: Bool, hevcEncode: Bool, hardwareH264: Bool, hardwareHevc: Bool, movContainer: Bool, maxExportWidth: Int64, maxExportHeight: Int64, maxFpsByHeight: [Int64: Int64], maxConcurrentVideoLayers: Int64, maxVisualSequences: Int64, maxTextureSize: Int64, maxPreviewLongSide: Int64, backgroundKind: BackgroundExportKind, backgroundGpu: Bool, voiceRecording: Bool, proxiesRecommended: Bool, holdFrame: Bool, fpsUpconversion: Bool, externalDrop: Bool, minSpeed: Double, maxSpeed: Double, maxAudioSpeed: Double, maxLutSize: Int64, planVersions: [Int64]) {
        self.supported = supported
        self.unsupportedReason = unsupportedReason
        self.tier = tier
        self.lowMemoryDevice = lowMemoryDevice
        self.h264Encode = h264Encode
        self.hevcEncode = hevcEncode
        self.hardwareH264 = hardwareH264
        self.hardwareHevc = hardwareHevc
        self.movContainer = movContainer
        self.maxExportWidth = maxExportWidth
        self.maxExportHeight = maxExportHeight
        self.maxFpsByHeight = maxFpsByHeight
        self.maxConcurrentVideoLayers = maxConcurrentVideoLayers
        self.maxVisualSequences = maxVisualSequences
        self.maxTextureSize = maxTextureSize
        self.maxPreviewLongSide = maxPreviewLongSide
        self.backgroundKind = backgroundKind
        self.backgroundGpu = backgroundGpu
        self.voiceRecording = voiceRecording
        self.proxiesRecommended = proxiesRecommended
        self.holdFrame = holdFrame
        self.fpsUpconversion = fpsUpconversion
        self.externalDrop = externalDrop
        self.minSpeed = minSpeed
        self.maxSpeed = maxSpeed
        self.maxAudioSpeed = maxAudioSpeed
        self.maxLutSize = maxLutSize
        self.planVersions = planVersions
    }
}

public struct PreviewClock: Hashable {
    public var timeUs: Int64
    public var playing: Bool
    public var rate: Double
    public var seq: Int64

    public init(timeUs: Int64, playing: Bool, rate: Double, seq: Int64) {
        self.timeUs = timeUs
        self.playing = playing
        self.rate = rate
        self.seq = seq
    }
}

public struct RgbaColor: Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }
}

public struct MediaCompatibility: Hashable {
    public var editable: Bool
    public var code: String?
    public var message: String?

    public init(editable: Bool, code: String? = nil, message: String? = nil) {
        self.editable = editable
        self.code = code
        self.message = message
    }
}

public struct MediaDrop: Hashable {
    public var items: [PickedMedia]
    public var x: Double
    public var y: Double

    public init(items: [PickedMedia], x: Double, y: Double) {
        self.items = items
        self.x = x
        self.y = y
    }
}

public struct EditingMode: Hashable {
    public var kind: EditingModeKind
    public var itemId: String?

    public init(kind: EditingModeKind, itemId: String? = nil) {
        self.kind = kind
        self.itemId = itemId
    }
}

public struct EncodeSettings: Hashable {
    public var container: ExportContainer
    public var codec: VideoCodec
    public var width: Int64
    public var height: Int64
    public var fps: Int64
    public var videoBitrate: Int64
    public var audioBitrate: Int64
    public var audioSampleRate: Int64
    public var audioChannels: Int64
    public var keyframeIntervalMs: Int64
    public var stripLocation: Bool

    public init(container: ExportContainer, codec: VideoCodec, width: Int64, height: Int64, fps: Int64, videoBitrate: Int64, audioBitrate: Int64, audioSampleRate: Int64, audioChannels: Int64, keyframeIntervalMs: Int64, stripLocation: Bool) {
        self.container = container
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.videoBitrate = videoBitrate
        self.audioBitrate = audioBitrate
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
        self.keyframeIntervalMs = keyframeIntervalMs
        self.stripLocation = stripLocation
    }
}

public struct EngineEvent: Hashable {
    public var kind: EngineEventKind
    public var sessionId: String?
    public var jobId: String?
    public var clock: PreviewClock?
    public var previewEvent: PreviewEvent?
    public var progress: Double?
    public var jobDone: JobResult?
    public var failure: EngineFailure?
    public var exportProgress: ExportProgress?
    public var recorderLevel: Double?
    public var interruption: RecordingInterruption?
    public var signal: EngineSignal?
    public var drop: MediaDrop?
    public var recording: Bool?

    public init(kind: EngineEventKind, sessionId: String? = nil, jobId: String? = nil, clock: PreviewClock? = nil, previewEvent: PreviewEvent? = nil, progress: Double? = nil, jobDone: JobResult? = nil, failure: EngineFailure? = nil, exportProgress: ExportProgress? = nil, recorderLevel: Double? = nil, interruption: RecordingInterruption? = nil, signal: EngineSignal? = nil, drop: MediaDrop? = nil, recording: Bool? = nil) {
        self.kind = kind
        self.sessionId = sessionId
        self.jobId = jobId
        self.clock = clock
        self.previewEvent = previewEvent
        self.progress = progress
        self.jobDone = jobDone
        self.failure = failure
        self.exportProgress = exportProgress
        self.recorderLevel = recorderLevel
        self.interruption = interruption
        self.signal = signal
        self.drop = drop
        self.recording = recording
    }
}

public struct ExportJobRecord: Hashable {
    public var jobId: String
    public var state: ExportJobStateKind
    public var doneFraction: Double?
    public var result: ExportResult?
    public var savedToGallery: Bool
    public var savedUri: String?
    public var settings: EncodeSettings?

    public init(jobId: String, state: ExportJobStateKind, doneFraction: Double? = nil, result: ExportResult? = nil, savedToGallery: Bool, savedUri: String? = nil, settings: EncodeSettings? = nil) {
        self.jobId = jobId
        self.state = state
        self.doneFraction = doneFraction
        self.result = result
        self.savedToGallery = savedToGallery
        self.savedUri = savedUri
        self.settings = settings
    }
}

public struct ExportPreflight: Hashable {
    public var ok: Bool
    public var maxHeightForPlan: Int64?
    public var warnings: [ExportWarning]

    public init(ok: Bool, maxHeightForPlan: Int64? = nil, warnings: [ExportWarning]) {
        self.ok = ok
        self.maxHeightForPlan = maxHeightForPlan
        self.warnings = warnings
    }
}

public struct ExportProgress: Hashable {
    public var phase: ExportPhase
    public var fraction: Double
    public var framesDone: Int64
    public var framesTotal: Int64
    public var backgrounded: Bool
    public var pausedInBackground: Bool
    public var warnings: [ExportWarning]

    public init(phase: ExportPhase, fraction: Double, framesDone: Int64, framesTotal: Int64, backgrounded: Bool, pausedInBackground: Bool, warnings: [ExportWarning]) {
        self.phase = phase
        self.fraction = fraction
        self.framesDone = framesDone
        self.framesTotal = framesTotal
        self.backgrounded = backgrounded
        self.pausedInBackground = pausedInBackground
        self.warnings = warnings
    }
}

public struct ExportResult: Hashable {
    public var path: String
    public var bytes: Int64
    public var durationUs: Int64
    public var videoEncoderName: String
    public var hardwareEncoder: Bool

    public init(path: String, bytes: Int64, durationUs: Int64, videoEncoderName: String, hardwareEncoder: Bool) {
        self.path = path
        self.bytes = bytes
        self.durationUs = durationUs
        self.videoEncoderName = videoEncoderName
        self.hardwareEncoder = hardwareEncoder
    }
}

public struct ExportWarning: Hashable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct ExtractedSpeechAudio: Hashable {
    public var path: String
    public var frames: Int64
    public var durationUs: Int64
    public var sourceChannels: Int64
    public var sourceSampleRate: Int64
    public var codec: String

    public init(path: String, frames: Int64, durationUs: Int64, sourceChannels: Int64, sourceSampleRate: Int64, codec: String) {
        self.path = path
        self.frames = frames
        self.durationUs = durationUs
        self.sourceChannels = sourceChannels
        self.sourceSampleRate = sourceSampleRate
        self.codec = codec
    }
}

public struct EngineFailure: Hashable {
    public var code: String
    public var message: String
    public var itemId: String?
    public var mediaFingerprint: String?
    public var retryable: Bool

    public init(code: String, message: String, itemId: String? = nil, mediaFingerprint: String? = nil, retryable: Bool) {
        self.code = code
        self.message = message
        self.itemId = itemId
        self.mediaFingerprint = mediaFingerprint
        self.retryable = retryable
    }
}

public struct FileHandoffResult: Hashable {
    public var outcome: FileHandoffOutcome
    public var savedUri: String?

    public init(outcome: FileHandoffOutcome, savedUri: String? = nil) {
        self.outcome = outcome
        self.savedUri = savedUri
    }
}

public struct GeneratedAsset: Hashable {
    public var path: String
    public var sizeBytes: Int64
    public var durationUs: Int64?

    public init(path: String, sizeBytes: Int64, durationUs: Int64? = nil) {
        self.path = path
        self.sizeBytes = sizeBytes
        self.durationUs = durationUs
    }
}

public struct JobRequest: Hashable {
    public var kind: JobKind
    public var media: ResolvedMedia
    public var priority: JobPriority
    public var audioStream: Int64?
    public var sourceStartUs: Int64?
    public var sourceEndUs: Int64?
    public var sourceTimeUs: Int64?
    public var outputPath: String?
    public var plan: Data?

    public init(kind: JobKind, media: ResolvedMedia, priority: JobPriority, audioStream: Int64? = nil, sourceStartUs: Int64? = nil, sourceEndUs: Int64? = nil, sourceTimeUs: Int64? = nil, outputPath: String? = nil, plan: Data? = nil) {
        self.kind = kind
        self.media = media
        self.priority = priority
        self.audioStream = audioStream
        self.sourceStartUs = sourceStartUs
        self.sourceEndUs = sourceEndUs
        self.sourceTimeUs = sourceTimeUs
        self.outputPath = outputPath
        self.plan = plan
    }
}

public struct JobResult: Hashable {
    public var kind: JobKind
    public var asset: GeneratedAsset?
    public var peaks: WaveformPeaks?
    public var speech: ExtractedSpeechAudio?
    public var exportResult: ExportResult?

    public init(kind: JobKind, asset: GeneratedAsset? = nil, peaks: WaveformPeaks? = nil, speech: ExtractedSpeechAudio? = nil, exportResult: ExportResult? = nil) {
        self.kind = kind
        self.asset = asset
        self.peaks = peaks
        self.speech = speech
        self.exportResult = exportResult
    }
}

public struct LookSpec: Hashable {
    public var id: String
    public var lutUri: String
    public var lutSize: Int64
    public var intensity: Double

    public init(id: String, lutUri: String, lutSize: Int64, intensity: Double) {
        self.id = id
        self.lutUri = lutUri
        self.lutSize = lutSize
        self.intensity = intensity
    }
}

public struct LoopRange: Hashable {
    public var startUs: Int64
    public var endUs: Int64

    public init(startUs: Int64, endUs: Int64) {
        self.startUs = startUs
        self.endUs = endUs
    }
}

public struct MediaPickRequest: Hashable {
    public var source: MediaPickSource
    public var kinds: [MediaPickKind]
    public var multiple: Bool

    public init(source: MediaPickSource, kinds: [MediaPickKind], multiple: Bool) {
        self.source = source
        self.kinds = kinds
        self.multiple = multiple
    }
}

public struct MediaRef: Hashable {
    public var uri: String
    public var bookmark: Data?

    public init(uri: String, bookmark: Data? = nil) {
        self.uri = uri
        self.bookmark = bookmark
    }
}

public struct MediaStat: Hashable {
    public var sizeBytes: Int64
    public var modifiedMs: Int64?

    public init(sizeBytes: Int64, modifiedMs: Int64? = nil) {
        self.sizeBytes = sizeBytes
        self.modifiedMs = modifiedMs
    }
}

public struct PickedMedia: Hashable {
    public var uri: String
    public var displayName: String
    public var origin: PickOrigin
    public var isTemporaryCopy: Bool
    public var bookmark: Data?
    public var sizeBytes: Int64?

    public init(uri: String, displayName: String, origin: PickOrigin, isTemporaryCopy: Bool, bookmark: Data? = nil, sizeBytes: Int64? = nil) {
        self.uri = uri
        self.displayName = displayName
        self.origin = origin
        self.isTemporaryCopy = isTemporaryCopy
        self.bookmark = bookmark
        self.sizeBytes = sizeBytes
    }
}

public struct PlanAck: Hashable {
    public var rev: Int64
    public var structural: Bool
    public var applyMs: Int64

    public init(rev: Int64, structural: Bool, applyMs: Int64) {
        self.rev = rev
        self.structural = structural
        self.applyMs = applyMs
    }
}

public struct PowerState: Hashable {
    public var charging: Bool
    public var lowPowerMode: Bool

    public init(charging: Bool, lowPowerMode: Bool) {
        self.charging = charging
        self.lowPowerMode = lowPowerMode
    }
}

public struct PreviewConfig: Hashable {
    public var canvasWidth: Int64
    public var canvasHeight: Int64
    public var fps: Int64
    public var quality: PreviewQuality
    public var useProxies: Bool

    public init(canvasWidth: Int64, canvasHeight: Int64, fps: Int64, quality: PreviewQuality, useProxies: Bool) {
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.fps = fps
        self.quality = quality
        self.useProxies = useProxies
    }
}

public struct PreviewEvent: Hashable {
    public var kind: PreviewEventKind
    public var quality: PreviewQuality?
    public var width: Int64?
    public var height: Int64?
    public var failure: EngineFailure?

    public init(kind: PreviewEventKind, quality: PreviewQuality? = nil, width: Int64? = nil, height: Int64? = nil, failure: EngineFailure? = nil) {
        self.kind = kind
        self.quality = quality
        self.width = width
        self.height = height
        self.failure = failure
    }
}

public struct PreviewOpened: Hashable {
    public var sessionId: String
    public var textureId: Int64

    public init(sessionId: String, textureId: Int64) {
        self.sessionId = sessionId
        self.textureId = textureId
    }
}

public struct MediaProbe: Hashable {
    public var kind: MediaKind
    public var durationUs: Int64
    public var hasVideo: Bool
    public var hasAudio: Bool
    public var width: Int64?
    public var height: Int64?
    public var rotation: Int64
    public var nominalFrameRate: Int64?
    public var nominalFps: Double?
    public var variableFrameRate: Bool
    public var container: String?
    public var videoCodec: String?
    public var audioCodec: String?
    public var audioStreams: Int64
    public var channels: Int64?
    public var sampleRate: Int64?
    public var bitDepth: Int64?
    public var transfer: ColorTransfer
    public var sizeBytes: Int64
    public var editable: Bool
    public var issues: [String]

    public init(kind: MediaKind, durationUs: Int64, hasVideo: Bool, hasAudio: Bool, width: Int64? = nil, height: Int64? = nil, rotation: Int64, nominalFrameRate: Int64? = nil, nominalFps: Double? = nil, variableFrameRate: Bool, container: String? = nil, videoCodec: String? = nil, audioCodec: String? = nil, audioStreams: Int64, channels: Int64? = nil, sampleRate: Int64? = nil, bitDepth: Int64? = nil, transfer: ColorTransfer, sizeBytes: Int64, editable: Bool, issues: [String]) {
        self.kind = kind
        self.durationUs = durationUs
        self.hasVideo = hasVideo
        self.hasAudio = hasAudio
        self.width = width
        self.height = height
        self.rotation = rotation
        self.nominalFrameRate = nominalFrameRate
        self.nominalFps = nominalFps
        self.variableFrameRate = variableFrameRate
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.audioStreams = audioStreams
        self.channels = channels
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.transfer = transfer
        self.sizeBytes = sizeBytes
        self.editable = editable
        self.issues = issues
    }
}

public struct RecordedAsset: Hashable {
    public var path: String
    public var durationUs: Int64
    public var startLatencyUs: Int64

    public init(path: String, durationUs: Int64, startLatencyUs: Int64) {
        self.path = path
        self.durationUs = durationUs
        self.startLatencyUs = startLatencyUs
    }
}

public struct RenderedRangeSpec: Hashable {
    public var startUs: Int64
    public var endUs: Int64
    public var uri: String
    public var hash: String

    public init(startUs: Int64, endUs: Int64, uri: String, hash: String) {
        self.startUs = startUs
        self.endUs = endUs
        self.uri = uri
        self.hash = hash
    }
}

public struct ResolvedBookmark: Hashable {
    public var uri: String
    public var stale: Bool
    public var refreshedBookmark: Data?

    public init(uri: String, stale: Bool, refreshedBookmark: Data? = nil) {
        self.uri = uri
        self.stale = stale
        self.refreshedBookmark = refreshedBookmark
    }
}

public struct ResolvedMedia: Hashable {
    public var uri: String
    public var fingerprint: String
    public var bookmark: Data?
    public var isProxy: Bool

    public init(uri: String, fingerprint: String, bookmark: Data? = nil, isProxy: Bool) {
        self.uri = uri
        self.fingerprint = fingerprint
        self.bookmark = bookmark
        self.isProxy = isProxy
    }
}

public struct SeekAck: Hashable {
    public var requestedUs: Int64
    public var displayedFrameTimeUs: Int64
    public var displayedFrame: Int64
    public var seq: Int64

    public init(requestedUs: Int64, displayedFrameTimeUs: Int64, displayedFrame: Int64, seq: Int64) {
        self.requestedUs = requestedUs
        self.displayedFrameTimeUs = displayedFrameTimeUs
        self.displayedFrame = displayedFrame
        self.seq = seq
    }
}

public struct EngineSignal: Hashable {
    public var kind: EngineSignalKind
    public var thermalLevel: ThermalLevel?
    public var powerState: PowerState?

    public init(kind: EngineSignalKind, thermalLevel: ThermalLevel? = nil, powerState: PowerState? = nil) {
        self.kind = kind
        self.thermalLevel = thermalLevel
        self.powerState = powerState
    }
}

public struct ThumbnailRequest: Hashable {
    public var media: ResolvedMedia
    public var intervalMs: Int64
    public var tileIndex: Int64
    public var heightPx: Int64
    public var framesPerTile: Int64
    public var proxy: Bool

    public init(media: ResolvedMedia, intervalMs: Int64, tileIndex: Int64, heightPx: Int64, framesPerTile: Int64, proxy: Bool) {
        self.media = media
        self.intervalMs = intervalMs
        self.tileIndex = tileIndex
        self.heightPx = heightPx
        self.framesPerTile = framesPerTile
        self.proxy = proxy
    }
}

public struct ThumbnailTile: Hashable {
    public var encoded: Data
    public var frames: Int64
    public var frameWidthPx: Int64

    public init(encoded: Data, frames: Int64, frameWidthPx: Int64) {
        self.encoded = encoded
        self.frames = frames
        self.frameWidthPx = frameWidthPx
    }
}

public struct WaveformPeaks: Hashable {
    public var minMax: Data
    public var durationUs: Int64
    public var pairsPerSecond: Int64

    public init(minMax: Data, durationUs: Int64, pairsPerSecond: Int64) {
        self.minMax = minMax
        self.durationUs = durationUs
        self.pairsPerSecond = pairsPerSecond
    }
}
