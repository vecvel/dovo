// OWNER: NAT-01
//
// The native engine's player (docs/v1.2/player/NATIVE_ENGINE.md): Dovo's own container readers
// (Matroska, MPEG-TS, AVI, FLV, Ogg, ASF, and MP4 / MOV that AVPlayer refuses) feed Apple's
// renderers, so playback costs what AVPlayer costs. A packet carrying a new track configuration
// (a new programme or sequence header, the next Ogg link) swaps the audio decoder, and the video
// format, software decoder or decode path (hardware on the layer, or the picture pipeline).
//
// - Bytes: a local file or an http(s) link (range requests read ahead; playback waits while the
//   link catches up, reported as buffering).
// - Video: AVSampleBufferDisplayLayer decodes H.264 / HEVC / Dolby Vision on the media engine and
//   composes the picture (HDR included) with no CPU copy. It is also Picture in Picture's source.
//   Codecs the hardware does not take (MPEG-2 where VideoToolbox lacks it, Theora…) are decoded by
//   Dovo's own decoders on a decode queue (NativeVideoPipeline) and shown on the same layer, as
//   are interlaced H.264 / MPEG-2 tracks (decoded in hardware, deinterlaced by the pipeline). After
//   a seek on that path the clock starts once the picture at the target is on the layer (pre-roll).
// - Audio: AVSampleBufferAudioRenderer takes AAC / AC3 / E-AC3 / MP3 compressed; FLAC and ALAC
//   are decoded to PCM first (NativeAudioDecoder), every other codec by Dovo's own decoders.
// - Clock: one AVSampleBufferRenderSynchronizer drives both (play, pause, rate, seek).
// - Reading: a serial demux queue reads about a second ahead on a 25 ms pump (slower while paused);
//   a seek flushes both renderers, jumps to the cue before the target and decodes from that keyframe
//   with the frames before the target marked "do not display".
// - Subtitles: SRT, SSA/ASS (Dovo's CoreText renderer, attached fonts), teletext, and PGS, VobSub
//   and DVB pictures, plus subtitle files next to a local file, drawn above the picture by the
//   surface.
// - Background: with Picture in Picture the picture keeps going; without it the video is dropped
//   and only the sound plays, then the picture comes back with an exact seek on return.
// - AirPlay (NativeAirPlayCast): while the TV plays, the player holds: it reads nothing, its clock
//   follows the TV's, and its layer shows a "Playing on <TV>" card instead of the last frame, so
//   Picture in Picture keeps working (as a remote for the TV) and snapshots come from the TV's
//   position with a second reader.
//
// Control calls arrive on the main thread; everything the demux queue owns is touched only there.
// Nothing is logged, least of all a path, a URL, a title or a track name (rule 30).

import AVFoundation
import AVKit
import CoreImage
import UIKit
import VideoToolbox

public extension NativeProbe {
  /// `canPlay` for a candidate, read on a background queue.
  static func probe(_ url: URL) async -> NativePlayerCanPlay {
    await withCheckedContinuation { (continuation: CheckedContinuation<NativePlayerCanPlay, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        let opened: MediaReader?
        do {
          if url.pathExtension.lowercased() == "dovomerge" {
            opened = ArchiveSequenceReader.openForProbe(at: url)
          } else {
            opened = try MediaReaders.openChecked(url)
          }
        } catch {
          let reason = (error as? DiscError)?.message ?? "not readable"
          continuation.resume(returning: NativePlayerCanPlay(playable: false, hasVideo: true, hasAudio: true, reason: "native: \(reason)"))
          return
        }
        guard let demuxer = opened else {
          continuation.resume(returning: NativePlayerCanPlay(playable: false, hasVideo: false, hasAudio: false,
                                                         reason: "native: container not readable"))
          return
        }
        guard let plan = plan(demuxer) else {
          continuation.resume(returning: NativePlayerCanPlay(playable: false, hasVideo: true, hasAudio: true,
                                                         reason: "native: codec not supported"))
          return
        }
        continuation.resume(returning: NativePlayerCanPlay(playable: true, hasVideo: plan.video != nil,
                                                       hasAudio: !plan.audios.isEmpty, reason: nil))
      }
    }
  }
}

public final class NativePlayer: NSObject {
  private let onChange: () -> Void
  private let onRestorePip: () -> Void

  // Main-thread state.
  private var plan: NativeProbe.Plan?
  /// What the open file is and how it plays, for the statistics view (set once it opens).
  private var mediaInfo: NativePlayerMediaInfo?
  /// The file's chapters (a Blu-ray playlist's marks), for the state.
  private var chapterMsgs: [NativePlayerChapter] = []
  /// Why a disc didn't open (main thread; set before `open` returns false).
  public private(set) var openFailure: DiscError?
  private var subtitles: NativeSubtitles?
  /// The secondary subtitle: a second renderer for another track, drawn at the top.
  private var secondarySubtitles: NativeSubtitles?
  /// What a secondary renderer is made from (the file's tracks and fonts).
  private var subtitleSource: (tracks: [MediaTrack], attachments: [MediaAttachment])?
  /// The user's audio, picture and subtitle settings (NativePlayerSettings.swift).
  let settings: NativePlayerSettings
  private var subtitleIndex: NativeSubtitleIndex?
  private var url: URL?
  private var loading = false
  private var opened = false
  private var ended = false
  private var stalled = false
  private var startedOnce = false
  private var wantsPlay = false
  private var pausedBeforeReady = false
  private weak var timelineReader: ArchiveSequenceReader?
  private var errorCode: String?
  private var errorMessage: String?
  private var desiredRate: Float = 1
  private var durationNs: Int64 = 0
  private var pictureSize: CGSize = .zero
  private var selectedAudio: Int?
  private weak var surface: NativeVideoSurface?
  private var pip: AVPictureInPictureController?
  private var pipObservation: NSKeyValueObservation?
  private var pipActive = false
  private var pipStarting = false
  private var restoringFromPip = false
  private var surfaceInWindow = false
  private var pipRestoreCompletion: ((Bool) -> Void)?
  private var resumeAfterPipRestore = false
  private var autoPip = true
  private var videoSuspended = false
  private var tick: Timer?
  private var frameLink: CADisplayLink?
  private var tickCount = 0
  private var appTokens: [NSObjectProtocol] = []
  private var disposed = false
  /// The picture path for decoders (set once in `open`, before the demux queue uses it;
  /// thread-safe). It exists for the whole session and is active while the current video
  /// configuration has a decoder (`isActive`); otherwise the layer decodes and it idles.
  private var videoPipeline: NativeVideoPipeline?
  /// The two video paths and the order between them (set once in `open`; demux queue).
  private var videoPaths: NativeVideoPaths?
  /// While the software path decodes from the keyframe to a new position, the clock waits.
  private var prerolling = false
  private var prerollToken = 0
  private var seekGeneration = 0
  private var recoveries = 0
  /// Held for an AirPlay cast, and the cast that Picture in Picture's controls then drive.
  private var castHeld = false
  private weak var castRemote: NativeCastRemote?

  // Renderers (safe to use from the demux queue).
  private let displayLayer = AVSampleBufferDisplayLayer()
  private let audioRenderer = AVSampleBufferAudioRenderer()
  private let synchronizer = AVSampleBufferRenderSynchronizer()

  // Demux queue state.
  private let queue = DispatchQueue(label: "dovo.native.demux", qos: .userInitiated)
  private var pumpTimer: DispatchSourceTimer?
  private var demuxer: MediaReader?
  private var qRunning = false
  private var qVideoTrack = 0
  /// The track seeks align to: the video's, or an audio-only file's first audio track.
  private var qSeekTrack = 0
  private var qVideoFormat: CMVideoFormatDescription?
  /// MPEG-1 / MPEG-2 on the hardware path: the sequence header put in front of keyframes.
  private var qVideoKeyframePrefix: Data?
  private var qVideoFrameNs: Int64 = 41_708_333
  /// The video configuration being decoded (the track, or the last mid-stream format) and whether
  /// a decoder in the pipeline decodes it (else the layer, with [qVideoFormat]; neither: no
  /// picture until a configuration something decodes).
  private var qVideoConfig = MediaTrack()
  private var qAudioTrack: Int?
  private var qAudio: NativeFormats.Audio?
  /// Audio played this much later than the picture (negative: earlier); the user's audio delay.
  private var qAudioOffsetNs: Int64 = 0
  /// The user's audio processing (equalizer, night mode, levelling, downmix, boost), or nil.
  private var qProcessor: NativeAudioProcessor?
  /// Where the next audio frame starts on the continuous timeline (nil after a seek or a new
  /// audio track).
  private var qAudioNextNs: Int64?
  private var qDecoder: NativePcmDecoder?
  private var qVideoOff = false
  private var qHeld = false
  private var pendingAudio: [CMSampleBuffer] = []
  private var eof = false
  private var dropBeforeNs: Int64 = 0
  private var needKeyframe = true
  /// Video packets seen, for the developer trace (queue only).
  private var traceVideoPackets = 0
  /// Frames the display layer couldn't decode since the last seek (main thread): a stream the
  /// device can't decode reports an error instead of playing its sound over a black picture.
  private var decodeFailures = 0
  private var decodeFailureObserver: NSObjectProtocol?
  private var lastEndNs: Int64 = 0

  // Shared between the queue and the main thread.
  private let lock = NSLock()
  private var sharedEndNs: Int64?
  private var sharedBufferedNs: Int64 = 0
  /// What the video and the selected audio stream carry, measured from the packets read (most
  /// containers state no per-stream rates).
  private var videoRate = NativeBitrateMeter()
  private var audioRate = NativeBitrateMeter()

  /// How far ahead the queue reads (by time, so tiny packets like TrueHD's 1/1200 s ones and big
  /// ones alike), and a count cap that keeps memory bounded.
  private static let maxPendingNs: Int64 = 3_000_000_000
  private static let maxPendingCount = 6000
  /// Playback waits when less than this is read ahead (links), and resumes with [resumeAheadNs].
  private static let stallAheadNs: Int64 = 250_000_000
  private static let resumeAheadNs: Int64 = 2_000_000_000

  /// [settings] are the session's (they outlive one file: what the user set before or between
  /// files applies to the next one).
  public init(
    settings: NativePlayerSettings = NativePlayerSettings(),
    onChange: @escaping () -> Void,
    onRestorePip: @escaping () -> Void = {}
  ) {
    self.onChange = onChange
    self.onRestorePip = onRestorePip
    self.settings = settings
    super.init()
    displayLayer.videoGravity = .resizeAspect
    displayLayer.backgroundColor = UIColor.black.cgColor
    audioRenderer.audioTimePitchAlgorithm = .timeDomain
    // Spatial audio (AirPods, HomePod): the renderer may spatialize any layout our decoders tag
    // (5.1 … 7.1.4), and the session tells iOS the app plays multichannel content.
    audioRenderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
    try? AVAudioSession.sharedInstance().setSupportsMultichannelContent(true)
    observeApp()
  }

  // MARK: - Opening

  /// Opens [url]; false when the engine can't play it (the session then reports `unsupported` and
  /// the hybrid hands the file to libmpv).
  @MainActor
  public func open(_ request: NativePlayerOpenRequest, url: URL) async -> Bool {
    self.url = url
    pausedBeforeReady = false
    wantsPlay = request.autoplay
    loading = true
    onChange()
    let failure = DiscFailureBox()
    let made: (MediaReader, NativeProbe.Plan, NativeSubtitles, NativeVideoRoute?)? = await withCheckedContinuation { continuation in
      queue.async {
        // The hardware path on the layer; else a software decoder, or the fallback player when
        // nothing takes the stream. Interlaced H.264 / MPEG-2 decode in hardware into the picture path, which
        // deinterlaces.
        let opened: MediaReader?
        do {
          opened = try MediaReaders.openChecked(url)
        } catch {
          // A disc that can't play (encrypted, no title): say why rather than "not playable".
          failure.value = error as? DiscError
          opened = nil
        }
        guard let demuxer = opened, let plan = NativeProbe.plan(demuxer) else {
          continuation.resume(returning: nil)
          return
        }
        // An audio-only file has no route; a video nothing on this device decodes refuses the file.
        let route = plan.video.flatMap(NativeVideoRoute.choose)
        if plan.video != nil, route == nil {
          continuation.resume(returning: nil)
          return
        }
        let subtitles = NativeSubtitles(embedded: demuxer.tracks, attachments: demuxer.attachments, mediaURL: url)
        continuation.resume(returning: (demuxer, plan, subtitles, route))
      }
    }
    guard !disposed else { return false }
    openFailure = failure.value
    guard let (demuxer, plan, subtitles, route) = made else {
      loading = false
      NativeTrace.log("open: no plan or no route (unreadable, or no decoder for the video)")
      return false
    }
    if NativeTrace.on { Self.traceOpen(plan, route: route) }
    decodeFailureObserver = NotificationCenter.default.addObserver(
      forName: .AVSampleBufferDisplayLayerFailedToDecode, object: displayLayer, queue: .main) { [weak self] note in
      let error = note.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? NSError
      NativeTrace.log("layer failed to decode: \(error.map { "\($0.domain) \($0.code)" } ?? "-")")
      guard let self, !self.disposed else { return }
      self.decodeFailures += 1
      if self.decodeFailures == 8, self.errorCode == nil {
        self.fail("decode", "This video can't be decoded on this device")
      }
    }
    let frameNs = plan.video?.defaultDurationNs ?? 41_708_333
    // The picture path exists from the start, so a mid-stream format change can move to it.
    let sync = synchronizer
    let paths = NativeVideoPaths(sink: displayLayer, decoder: route?.decoder, frameNs: frameNs) {
      (NativeSamples.ns(sync.currentTime()), sync.rate > 0)
    }
    videoPaths = paths
    videoPipeline = paths.pipeline
    if settings.forceDeinterlace { applyDeinterlace() }
    applyVideoAdjust()
    self.plan = plan
    self.subtitles = subtitles
    subtitleSource = (demuxer.tracks, demuxer.attachments)
    if let style = settings.subtitleStyle { subtitles.applyStyle(style) }
    applyAudioSettings()
    subtitles.select(subtitles.defaultTrackId)
    // Every event of the text tracks, read once in the background: a seek (or an AirPlay segment)
    // then shows an event that started long before it.
    subtitleIndex = NativeSubtitleIndex.start(url: url, tracks: demuxer.tracks)
    if let subtitleIndex { subtitles.adopt(subtitleIndex) }
    timelineReader = demuxer as? ArchiveSequenceReader
    durationNs = demuxer.durationNs
    pictureSize = plan.video.map(NativeFormats.displaySize) ?? .zero
    surface?.nativePictureSize = pictureSize
    let audio = plan.audios.first { $0.track.isDefault } ?? plan.audios.first
    selectedAudio = audio?.track.number
    desiredRate = Self.clampRate(Float(request.rate))
    audioRenderer.volume = Float(min(max(request.volume, 0), 1))
    settings.volume = min(max(request.volume, 0), 3)
    audioRenderer.isMuted = request.muted
    synchronizer.addRenderer(displayLayer)
    if audio != nil { synchronizer.addRenderer(audioRenderer) }
    let startNs = max(0, request.startMs ?? 0) * 1_000_000
    await onQueue {
      self.demuxer = demuxer
      // An audio-only file: no packet matches track 0; seeks use the audio track's timing.
      self.qAudioOffsetNs = self.settings.audioDelayMs * 1_000_000
      self.qVideoTrack = plan.video?.number ?? 0
      self.qSeekTrack = plan.video?.number ?? (plan.audios.first?.track.number ?? 0)
      self.qVideoFormat = route?.format
      self.qVideoKeyframePrefix = plan.video.flatMap { route?.format == nil ? nil : NativeFormats.mpegSequenceHeader($0) }
      self.qVideoFrameNs = frameNs
      self.qVideoConfig = plan.video ?? MediaTrack()
      self.setAudio(audio?.track.number, audio?.format)
      self.qRunning = true
      self.restart(atNs: startNs)
      self.startPumping()
    }
    synchronizer.setRate(0, time: NativeSamples.time(ns: startNs))
    let bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    mediaInfo = Self.mediaInfo(reader: demuxer, plan: plan, route: route,
                               bytes: (demuxer as? MediaDiscInfo)?.discBytes ?? bytes)
    if let disc = demuxer as? MediaDiscInfo { mediaInfo?.container = disc.discName }
    chapterMsgs = ((demuxer as? MediaChapterProviding)?.chapters ?? []).map {
      NativePlayerChapter(startMs: $0.startNs / 1_000_000, title: $0.title)
    }
    // Loading until here: the file is listed (tracks, duration) but takes no commands before it is open.
    loading = false
    opened = true
    startTick()
    let token = beginPreroll()
    if wantsPlay && !pausedBeforeReady && !disposed {
      play()
    } else {
      wantsPlay = false
    }
    onChange()
    if prerolling { Task { @MainActor in await self.endPreroll(token, atNs: startNs) } }
    return true
  }

  // MARK: - Pre-roll

  /// The clock stays stopped from here until `endPreroll` (software path only): the decode queue
  /// decodes from the keyframe to the position without any picture counting as late.
  @MainActor
  private func beginPreroll() -> Int {
    prerollToken += 1
    prerolling = videoPipeline?.isActive == true
    return prerollToken
  }

  /// Waits for the first picture at [ns] to be on the layer, then starts the clock there when
  /// playback is wanted (unless a later seek took over).
  @MainActor
  private func endPreroll(_ token: Int, atNs ns: Int64) async {
    if let pipeline = videoPipeline { await pipeline.waitForPreroll(timeout: Self.prerollTimeout) }
    guard token == prerollToken, !disposed else { return }
    prerolling = false
    synchronizer.setRate(wantsPlay && !stalled && !ended ? desiredRate : 0, time: NativeSamples.time(ns: ns))
    pip?.invalidatePlaybackState()
    onChange()
  }

  /// The longest the clock waits for a pre-roll (a broken stream starts anyway).
  private static let prerollTimeout: TimeInterval = 5

  /// Runs [body] on the demux queue and waits for it.
  @MainActor
  private func onQueue(_ body: @escaping () -> Void) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async {
        body()
        continuation.resume()
      }
    }
  }

  // MARK: - Demux queue

  /// The audio the queue feeds (queue only).
  private func setAudio(_ track: Int?, _ format: NativeFormats.Audio?) {
    if track != qAudioTrack {
      lock.lock()
      audioRate = NativeBitrateMeter()
      lock.unlock()
    }
    qAudioTrack = track
    qAudio = format
    if let rate = format?.sampleRate { NativeAudioSessionGate.preferSampleRate(rate) }
    // Audio the renderer could take compressed is decoded here too while processing is on.
    let process = qProcessor != nil
    qDecoder = format.flatMap { $0.passthrough == nil || process ? $0.makeDecoder() : nil }
    qProcessor?.reset()
    qAudioNextNs = nil
  }

  private func startPumping() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(10))
    timer.setEventHandler { [weak self] in self?.pump() }
    timer.resume()
    pumpTimer = timer
  }

  /// Slower pumping while paused: the renderers are full and nothing moves.
  private func setPumpInterval(playing: Bool) {
    queue.async {
      self.pumpTimer?.schedule(deadline: .now(), repeating: .milliseconds(playing ? 25 : 150), leeway: .milliseconds(10))
    }
  }

  /// Flushes both renderers and reads again from the keyframe before [ns] (queue only).
  private func restart(atNs ns: Int64) {
    // The decode queue stops first, so no picture of the old position reaches the layer after.
    videoPaths?.reset(showFromNs: ns)
    displayLayer.flush()
    audioRenderer.flush()
    qDecoder?.reset()
    qProcessor?.reset()
    qAudioNextNs = nil
    pendingAudio.removeAll()
    eof = false
    lastEndNs = ns
    lock.lock()
    sharedEndNs = nil
    sharedBufferedNs = ns
    // Rates are measured over contiguous stretches; a seek starts new ones.
    videoRate.restart()
    audioRate.restart()
    lock.unlock()
    subtitles?.clearEmbedded()
    secondarySubtitles?.clearEmbedded()
    dropBeforeNs = ns
    needKeyframe = true
    // Far enough back for the audio decoder's pre-roll (frames before [ns] stay hidden).
    demuxer?.seek(toNs: ns > 0 ? max(0, ns - (qDecoder?.preRollNs ?? 0)) : 0, videoTrack: qSeekTrack)
    pump()
  }

  private func pump() {
    guard qRunning, !qHeld, let demuxer else { return }
    drain()
    var reads = 0
    let software = videoPipeline
    let feedHasRoom = { self.videoPaths?.feed.hasRoom(maxNs: Self.maxPendingNs, maxCount: Self.maxPendingCount) != false }
    while !eof, reads < 2000, feedHasRoom(), Self.room(pendingAudio), software?.hasRoom != false {
      let videoWants = !qVideoOff && (videoPaths?.software == true || displayLayer.isReadyForMoreMediaData)
      let audioWants = qAudio != nil && audioRenderer.isReadyForMoreMediaData
      if !videoWants && !audioWants { break }
      guard let packet = demuxer.nextPacket() else {
        eof = true
        software?.endOfStream()
        drainAudio()
        break
      }
      reads += 1
      route(packet)
      drain()
    }
    software?.service()
    lock.lock()
    sharedBufferedNs = lastEndNs
    if eof { sharedEndNs = lastEndNs }
    lock.unlock()
  }

  /// At the end of the file: the sound the audio decoder still holds (whole frames the last
  /// packet carried that only a following packet would have released), right after the rest.
  private func drainAudio() {
    guard let decoder = qDecoder, let next = qAudioNextNs ?? (lastEndNs > 0 ? lastEndNs : nil),
          let decoded = decoder.drain(ptsNs: next) else { return }
    let sample = qProcessor?.process(decoded) ?? decoded
    pendingAudio.append(sample)
    lastEndNs = max(lastEndNs, next + NativeSamples.ns(CMSampleBufferGetDuration(decoded)))
  }

  /// Whether [queue] may take more: under [maxPendingNs] of media and [maxPendingCount] buffers.
  private static func room(_ queue: [CMSampleBuffer]) -> Bool {
    guard let first = queue.first, let last = queue.last else { return true }
    guard queue.count < maxPendingCount else { return false }
    let span = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(last)) - NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(first))
    return span < maxPendingNs
  }

  private func drain() {
    // Compressed frames go out in their epoch's turn (NativeVideoOutputOrder): after every
    // picture of a software stretch before them, before any picture of one after them.
    videoPaths?.feed.drain()
    while let frame = pendingAudio.first, audioRenderer.isReadyForMoreMediaData {
      audioRenderer.enqueue(frame)
      pendingAudio.removeFirst()
    }
  }

  /// A mid-stream configuration change of the video track (a new PMT or sequence header, another
  /// MP4 sample description, the next Ogg link), from this packet on. The path is chosen again as
  /// at open: a new format on the layer's hardware path, a new decoder in the picture pipeline
  /// (the old one first hands over what it holds back), or a move between the two in either
  /// direction with the frames kept in order. The clock never stops, so sound and the timeline go
  /// on unchanged; the picture size follows. A configuration nothing decodes shows no new picture
  /// (the sound plays on) until one that something decodes.
  private func reconfigureVideo(_ track: MediaTrack) {
    if let frame = track.defaultDurationNs { qVideoFrameNs = frame }
    guard !NativeVideoRoute.sameConfiguration(track, qVideoConfig) else { return }
    qVideoConfig = track
    let route = NativeVideoRoute.choose(track)
    qVideoFormat = route?.format
    qVideoKeyframePrefix = route?.format == nil ? nil : NativeFormats.mpegSequenceHeader(track)
    // A move between the paths opens an output epoch: frames of the new path wait until every
    // frame of the old one is out, however soon another switch follows.
    videoPaths?.switchTo(route?.decoder, frameNs: qVideoFrameNs)
    // The new configuration decodes from its first keyframe.
    needKeyframe = true
    let size = NativeFormats.displaySize(track)
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.disposed, size != self.pictureSize else { return }
      self.pictureSize = size
      self.surface?.nativePictureSize = size
      self.onChange()
    }
  }

  private func route(_ p: MediaPacket) {
    if p.track == qVideoTrack || p.track == qAudioTrack {
      lock.lock()
      if p.track == qVideoTrack { videoRate.add(bytes: p.data.count, ptsNs: p.ptsNs, durationNs: p.durationNs) }
      else { audioRate.add(bytes: p.data.count, ptsNs: p.ptsNs, durationNs: p.durationNs) }
      lock.unlock()
    }
    if p.track == qVideoTrack {
      if NativeTrace.on {
        traceVideoPackets += 1
        if traceVideoPackets <= 30 || traceVideoPackets % 500 == 0 {
          NativeTrace.log("video #\(traceVideoPackets) pts=\(p.ptsNs / 1_000_000)ms dts=\(p.dtsNs.map { "\($0 / 1_000_000)ms" } ?? "-") "
            + "dur=\(p.durationNs.map { "\($0 / 1_000_000)ms" } ?? "-") key=\(p.keyframe) decodeOnly=\(p.decodeOnly) "
            + "waitKey=\(needKeyframe) \(NativeTrace.hex(p.data, 12))")
        }
      }
      if let track = p.format { reconfigureVideo(track) }
      lastEndNs = max(lastEndNs, p.ptsNs + (p.durationNs ?? qVideoFrameNs))
      guard !qVideoOff else { return }
      if needKeyframe {
        guard p.keyframe else { return }
        needKeyframe = false
      }
      if videoPaths?.software == true, let software = videoPipeline {
        software.submit(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe, decodeOnly: p.decodeOnly)
        return
      }
      guard let format = qVideoFormat else { return }
      var data = p.data
      if p.keyframe, let header = qVideoKeyframePrefix { data = NativeFormats.withMpegSequenceHeader(data, header: header) }
      if let sample = NativeSamples.video(data, format: format, ptsNs: p.ptsNs, durationNs: p.durationNs,
                                          keyframe: p.keyframe, hidden: p.ptsNs < dropBeforeNs || p.decodeOnly) {
        videoPaths?.appendLayer(sample)
      }
    } else if p.track == qAudioTrack, var audio = qAudio {
      // A new audio configuration mid-stream (another programme, the next Ogg link): a new decoder
      // or compressed format from this packet on.
      if let track = p.format, let format = NativeFormats.audio(track) {
        setAudio(p.track, format)
        audio = format
      }
      let pts = continuousAudioPts(p.ptsNs - audio.delayNs + qAudioOffsetNs, frameNs: audio.frameNs)
      let end = pts + audio.frameNs
      lastEndNs = max(lastEndNs, end)
      if let decoder = qDecoder {
        // Decoded audio: the pre-roll before a seek target primes the decoder, and what comes out
        // before the target (or before the start: priming) and the container's end padding is cut.
        guard end > dropBeforeNs - decoder.preRollNs, let decoded = decoder.decode(p.data, ptsNs: pts) else {
          qAudioNextNs = nil
          return
        }
        // A frame that only primes the decoder (an edit list's lead-in): its sound isn't played.
        guard !p.decodeOnly else {
          qAudioNextNs = nil
          return
        }
        // The decoded length is exact: the next frame starts where this one ends.
        let decodedNs = NativeSamples.ns(CMSampleBufferGetDuration(decoded))
        if decodedNs > 0 { qAudioNextNs = pts + decodedNs }
        guard let sample = p.trimmedAudio(decoded, fromNs: max(dropBeforeNs, 0)) else { return }
        pendingAudio.append(qProcessor?.process(sample) ?? sample)
      } else {
        guard end > dropBeforeNs, !p.decodeOnly, let format = audio.passthrough,
              let sample = NativeSamples.audio(p.data, format: format, ptsNs: pts) else { return }
        pendingAudio.append(sample)
      }
    } else if p.track == secondarySubtitles?.selectedEmbeddedTrack, p.track != subtitles?.selectedEmbeddedTrack {
      secondarySubtitles?.ingest(p)
    } else if p.track == subtitles?.selectedEmbeddedTrack {
      subtitles?.ingest(p)
    }
  }

  /// One continuous audio timeline, as other players keep it: containers store times rounded (to
  /// the millisecond in Matroska, so a 21.333 ms AAC frame lands up to half a millisecond early or
  /// late), and the audio renderer hears every such gap or overlap as a discontinuity, cutting the
  /// sound in and out many times a second. A frame whose time is within the rounding of where the
  /// previous one ended starts exactly there; a real jump (a seek, a gap in the file, a new
  /// programme) is kept. Queue only.
  private func continuousAudioPts(_ raw: Int64, frameNs: Int64) -> Int64 {
    var pts = raw
    if let next = qAudioNextNs, abs(raw - next) <= tolerance(frameNs) { pts = next }
    // Decoded audio replaces this with its exact decoded length right after.
    qAudioNextNs = frameNs > 0 ? pts + frameNs : nil
    return pts
  }

  /// How far a stored time may sit from the continuous one and still be rounding: 2 ms, or a
  /// quarter frame for long frames.
  private func tolerance(_ frameNs: Int64) -> Int64 { max(2_000_000, frameNs / 4) }

  /// After a seek on a Matroska link whose text subtitle the index doesn't hold (no subtitle Cues):
  /// the events that started up to a minute before [target] are read from the clusters the video's
  /// Cues place there, the subtitle's blocks only, at most 16 MB, in the background. A long sign
  /// that began before the seek point shows at once instead of only after the next event.
  private func lookBackForSubtitles(beforeNs target: Int64, generation gen: Int) {
    guard let url, !url.isFileURL, let subtitles, let track = subtitles.textTrackNeedingLookback,
          let videoTrack = plan?.video?.number else { return }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let mkv = MediaReaders.open(url) as? CoreMatroskaReader else { return }
      let clusters = mkv.cueClusters(track: videoTrack, fromNs: target - 60_000_000_000, toNs: target)
      guard let last = clusters.last else { return }
      let budget: Int64 = 16 * 1024 * 1024
      mkv.trackFilter = [track]
      for cluster in clusters where last.offset - cluster.offset <= budget {
        guard let self, !self.disposed, self.seekGeneration == gen else { return }
        for p in mkv.packets(inClusterAt: cluster.offset) where p.track == track && p.ptsNs < target {
          subtitles.ingest(p)
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.disposed, self.seekGeneration == gen else { return }
        self.updateSubtitle(force: true)
      }
    }
  }

  // MARK: - Playback

  private static func clampRate(_ rate: Float) -> Float {
    rate.isFinite && rate > 0 ? min(max(rate, 0.25), 4) : 1
  }

  private var currentNs: Int64 {
    let ns = NativeSamples.ns(synchronizer.currentTime())
    return max(0, durationNs > 0 ? min(ns, durationNs) : ns)
  }

  private var isPlaying: Bool { synchronizer.rate > 0 }

  private var bufferedNs: Int64 {
    lock.lock()
    defer { lock.unlock() }
    return sharedBufferedNs
  }

  private var endNs: Int64? {
    lock.lock()
    defer { lock.unlock() }
    return sharedEndNs
  }

  public func play() {
    pausedBeforeReady = false
    wantsPlay = true
    guard opened, errorCode == nil else { return }
    NativeAudioSessionGate.activate()
    startedOnce = true
    if ended {
      ended = false
      Task { @MainActor in
        await self.seek(positionMs: 0, exact: true)
        if self.wantsPlay { self.startRate() }
      }
      return
    }
    startRate()
  }

  private func startRate() {
    if !stalled, !prerolling { synchronizer.rate = desiredRate }
    setPumpInterval(playing: true)
    updateFrameLink()
    pip?.invalidatePlaybackState()
    onChange()
  }

  public func pause() {
    if !restoringFromPip {
      resumeAfterPipRestore = false
    }
    pausedBeforeReady = true
    wantsPlay = false
    stalled = false
    synchronizer.rate = 0
    setPumpInterval(playing: false)
    updateFrameLink()
    pip?.invalidatePlaybackState()
    onChange()
  }

  @MainActor
  public func seek(positionMs: Int64, exact: Bool) async {
    decodeFailures = 0
    guard opened else { return }
    seekGeneration += 1
    let gen = seekGeneration
    var target = max(0, positionMs) * 1_000_000
    if durationNs > 0 { target = min(target, max(0, durationNs - 1_000_000)) }
    let resume = wantsPlay
    ended = false
    synchronizer.setRate(0, time: NativeSamples.time(ns: target))
    let token = beginPreroll()
    let ns = target
    await onQueue { self.restart(atNs: ns) }
    guard gen == seekGeneration, !disposed else { return }
    lookBackForSubtitles(beforeNs: target, generation: gen)
    // The target may lie in another video configuration than where playback was: the path after
    // the restart decides (its first packets have been read by now).
    if prerolling || videoPipeline?.isActive == true {
      // The software path starts the clock once the picture at the target is on the layer (a
      // pre-roll begun on it ends at once if the target turned out to be on the layer's path).
      prerolling = true
      updateSubtitle(force: true)
      onChange()
      await endPreroll(token, atNs: target)
      guard gen == seekGeneration, !disposed else { return }
    } else {
      synchronizer.setRate(resume && !stalled ? desiredRate : 0, time: NativeSamples.time(ns: target))
    }
    updateSubtitle(force: true)
    pip?.invalidatePlaybackState()
    onChange()
  }

  public func setRate(_ rate: Double) {
    desiredRate = Self.clampRate(Float(rate))
    if isPlaying { synchronizer.rate = desiredRate }
    onChange()
  }

  public func setAudioFilter(_ filter: NativeAudioFilter) {
    settings.audioFilter = filter
    applyAudioSettings()
  }

  /// Picture adjustments apply to every picture the engine hands the display layer itself.
  public func setVideoAdjust(_ adjust: NativeVideoAdjust) {
    settings.videoAdjust = adjust
    applyVideoAdjust()
  }

  public func setDeinterlace(_ on: Bool) {
    settings.forceDeinterlace = on
    applyDeinterlace()
  }

  @MainActor
  public func setSubtitleStyle(_ style: NativeSubtitleStyle) {
    settings.subtitleStyle = style
    applySubtitleStyle()
  }

  /// Restyles the open file's subtitles and redraws the current one.
  @MainActor
  func applySubtitleStyle() {
    guard let style = settings.subtitleStyle, let subtitles else { return }
    subtitles.applyStyle(style)
    updateSubtitle(force: true)
  }

  func applyVideoAdjust() { videoPipeline?.setAdjust(settings.videoAdjust) }

  /// Forced deinterlacing: every picture through the deinterlacer at field rate; off, interlaced
  /// pictures still deinterlace from the stream's own flags.
  func applyDeinterlace() {
    videoPipeline?.setForceDeinterlace(settings.forceDeinterlace)
  }

  /// The volume asked for, 0–3 (the renderer plays up to 1; the processor boosts above).
  private var requestedVolume: Double {
    get { settings.volume }
    set { settings.volume = newValue }
  }

  /// Hands the audio settings to the demux queue's processor. Turning processing on or off for
  /// audio the renderer takes compressed switches its decode path, so the audio is read again
  /// from the playhead.
  func applyAudioSettings() {
    let wanted = NativeAudioProcessor.Settings(settings.audioFilter, volume: settings.volume)
    queue.async { [self] in
      let had = qProcessor != nil
      if wanted.isNeutral {
        qProcessor = nil
      } else if let processor = qProcessor {
        processor.update(wanted)
      } else {
        qProcessor = NativeAudioProcessor(settings: wanted)
      }
      let switched = had != (qProcessor != nil) && qAudio?.passthrough != nil
      guard switched else { return }
      setAudio(qAudioTrack, qAudio)
      DispatchQueue.main.async { [self] in
        guard opened else { return }
        Task { @MainActor in await self.seek(positionMs: self.currentNs / 1_000_000, exact: true) }
      }
    }
  }

  /// Subtitles shown this much later than their timestamps (negative: earlier).
  private var subtitleDelayNs: Int64 { settings.subtitleDelayMs * 1_000_000 }

  /// The user's subtitle delay; takes effect on the next frame.
  @MainActor
  public func setSubtitleDelay(ms: Int64) {
    settings.subtitleDelayMs = ms
    updateSubtitle(force: true)
  }

  /// The user's audio delay: audio queued from here on is shifted, and what is already queued is
  /// read again from the playhead (an exact seek) so the change is heard at once.
  @MainActor
  public func setAudioDelay(ms: Int64) async {
    guard opened else { return }
    settings.audioDelayMs = ms
    let ns = ms * 1_000_000
    await onQueue { self.qAudioOffsetNs = ns }
    await seek(positionMs: currentNs / 1_000_000, exact: true)
  }

  /// Loads a subtitle file and shows it; false when it can't be read.
  @MainActor
  public func addSubtitleFile(_ url: URL) -> Bool {
    guard opened, let subtitles, let id = subtitles.addFile(url) else { return false }
    if let style = settings.subtitleStyle { subtitles.applyStyle(style) }
    subtitles.select(id)
    updateSubtitle(force: true)
    onChange()
    return true
  }

  public func setVolume(_ volume: Double) {
    requestedVolume = min(max(volume, 0), 3)
    applyAudioSettings()
    audioRenderer.volume = Float(min(max(volume, 0), 1))
    onChange()
  }

  public func setMuted(_ muted: Bool) {
    audioRenderer.isMuted = muted
    onChange()
  }

  public func setGravity(_ value: AVLayerVideoGravity) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    displayLayer.videoGravity = value
    CATransaction.commit()
    surface?.nativeGravity = value
    updateSubtitle(force: true)
  }

  public func stepFrames(_ count: Int64) {
    guard opened, count != 0, let plan, let video = plan.video else { return }
    pause()
    let frame = video.defaultDurationNs ?? 41_708_333
    let target = currentNs + Int64(max(min(count, 1000), -1000)) * frame
    Task { @MainActor in await self.seek(positionMs: max(0, target) / 1_000_000, exact: true) }
  }

  // MARK: - Tracks

  /// Shows [trackId] as the secondary subtitle at the top of the picture (nil: none). Another
  /// renderer reads that track (an embedded one from around now, after a quick exact seek), in the
  /// user's style, moved to the top so the two never overlap.
  @MainActor
  public func selectSecondarySubtitle(_ trackId: String?) {
    guard opened, let url, let source = subtitleSource else { return }
    guard let trackId, trackId != subtitles?.selectedId else {
      secondarySubtitles = nil
      surface?.setNativeSecondarySubtitle(nil)
      onChange()
      return
    }
    let second = NativeSubtitles(embedded: source.tracks, attachments: source.attachments, mediaURL: url)
    guard second.tracks.contains(where: { $0.id == trackId }) else { return }
    if let style = settings.subtitleStyle { second.applyStyle(style) }
    second.placeAtTop()
    if let subtitleIndex { second.adopt(subtitleIndex) }
    second.select(trackId)
    secondarySubtitles = second
    if trackId.hasPrefix("s") {
      let now = currentNs / 1_000_000
      Task { @MainActor in await self.seek(positionMs: now, exact: true) }
    }
    updateSubtitle(force: true)
    onChange()
  }

  public func selectTrack(kind: String, trackId: String?) {
    guard opened, let plan else { return }
    switch kind {
    case "audio":
      guard let trackId, trackId.hasPrefix("a"), let number = Int(trackId.dropFirst()),
            number != selectedAudio, let entry = plan.audios.first(where: { $0.track.number == number }) else { return }
      selectedAudio = number
      let format = entry.format
      queue.async { self.setAudio(number, format) }
    case "subtitle":
      if let trackId, subtitles?.tracks.contains(where: { $0.id == trackId }) != true { return }
      subtitles?.select(trackId)
      surface?.setNativeSubtitle(nil)
      // A sidecar file is all in memory; an embedded track reads its lines around now again.
      if trackId == nil || trackId?.hasPrefix("x") == true {
        updateSubtitle(force: true)
        onChange()
        return
      }
    default:
      return
    }
    let now = currentNs / 1_000_000
    Task { @MainActor in await self.seek(positionMs: now, exact: true) }
    onChange()
  }

  private var tracks: [NativePlayerTrack] {
    guard let plan else { return [] }
    var out: [NativePlayerTrack] = []
    if let video = plan.video {
      out.append(NativePlayerTrack(id: "v\(video.number)", kind: "video", selected: true, title: video.name,
                            language: video.language))
    }
    for (track, _) in plan.audios {
      out.append(NativePlayerTrack(
        id: "a\(track.number)",
        kind: "audio",
        selected: track.number == selectedAudio,
        title: track.name,
        language: track.language,
        languageName: NativeMediaNames.localizedLanguage(track.language),
        channelLayout: NativeMediaNames.channels(track.channels)
      ))
    }
    let selected = subtitles?.selectedId
    for track in subtitles?.tracks ?? [] {
      out.append(NativePlayerTrack(
        id: track.id,
        kind: "subtitle",
        selected: track.id == selected,
        title: track.title,
        language: track.language,
        languageName: NativeMediaNames.localizedLanguage(track.language),
        isForced: track.isForced ? true : nil
      ))
    }
    return out
  }

  // MARK: - Tick (subtitles, buffering, the end, renderer errors, state pushes)

  private func startTick() {
    tick?.invalidate()
    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.onTick() }
    RunLoop.main.add(timer, forMode: .common)
    tick = timer
  }

  private func onTick() {
    guard opened, !disposed, !castHeld else { return }
    tickCount += 1
    if let seq = timelineReader, seq.durationNs != durationNs {
      durationNs = seq.durationNs
      chapterMsgs = seq.chapters.map {
        NativePlayerChapter(startMs: $0.startNs / 1_000_000, title: $0.title)
      }
      onChange()
    }
    if frameLink == nil { updateSubtitle(force: false) }
    if NativeTrace.on, tickCount % 10 == 0 {
      NativeTrace.log("tick clock=\(currentNs / 1_000_000)ms rate=\(synchronizer.rate) layer=\(displayLayer.status.rawValue) "
        + "ready=\(displayLayer.isReadyForMoreMediaData) flush=\(displayLayer.requiresFlushToResumeDecoding) "
        + "error=\((displayLayer.error as NSError?).map { "\($0.domain) \($0.code)" } ?? "-") "
        + "audio=\(audioRenderer.status.rawValue) picture=\(Int(pictureSize.width))x\(Int(pictureSize.height)) "
        + "videoKbps=\(Int(videoRate.kbps ?? -1)) audioKbps=\(Int(audioRate.kbps ?? -1))")
    }
    if displayLayer.status == .failed || audioRenderer.status == .failed { recover() }
    let now = currentNs
    if !ended, let end = endNs, now >= end - 40_000_000 {
      ended = true
      wantsPlay = false
      stalled = false
      synchronizer.rate = 0
      setPumpInterval(playing: false)
      updateFrameLink()
      pip?.invalidatePlaybackState()
      onChange()
      return
    }
    // Links: wait while too little is read ahead, go on once enough is.
    if wantsPlay, !ended {
      let ahead = bufferedNs - now
      let complete = endNs != nil
      if !stalled, isPlaying, !complete, ahead < Self.stallAheadNs {
        stalled = true
        synchronizer.rate = 0
        onChange()
      } else if stalled, complete || ahead > Self.resumeAheadNs {
        stalled = false
        if !prerolling { synchronizer.rate = desiredRate }
        onChange()
      }
    }
    // A state every 250 ms while playing (Dart's clock).
    if isPlaying || stalled, tickCount % 3 == 0 { onChange() }
  }

  /// A renderer that failed (the media engine was taken, e.g. in the background) reads again from
  /// where playback is; after three failures in a row the player reports `decode`.
  private func recover() {
    recoveries += 1
    if recoveries > 3 {
      fail("decode", "native renderer failed")
      return
    }
    let now = currentNs / 1_000_000
    Task { @MainActor in
      await self.seek(positionMs: now, exact: true)
      if self.displayLayer.status != .failed { self.recoveries = 0 }
    }
  }

  private func fail(_ code: String, _ message: String) {
    errorCode = code
    errorMessage = message
    wantsPlay = false
    synchronizer.rate = 0
    onChange()
  }

  /// Draws the subtitle picture for now on the surface ([force]: even when unchanged).
  private func updateSubtitle(force: Bool) {
    guard let surface, let subtitles else { return }
    if castHeld {
      surface.setNativeSubtitle(nil, force: force)
      return
    }
    let image = subtitles.image(atNs: currentNs - subtitleDelayNs, size: surface.nativeSubtitlePixelSize)
    surface.setNativeSubtitle(image?.image, force: force)
    let second = secondarySubtitles?.image(atNs: currentNs - subtitleDelayNs, size: surface.nativeSubtitlePixelSize)
    surface.setNativeSecondarySubtitle(second?.image, force: force)
    let animated = (image?.animated ?? false) || (second?.animated ?? false)
    if animated != (frameLink != nil) { updateFrameLink(animated: animated) }
  }

  /// A per-frame refresh while animated subtitles play (moves, fades, karaoke).
  private func updateFrameLink(animated: Bool? = nil) {
    let wanted = (animated ?? (frameLink != nil)) && isPlaying
    if wanted, frameLink == nil {
      let link = CADisplayLink(target: FrameTarget(self), selector: #selector(FrameTarget.step))
      link.preferredFramesPerSecond = 30
      link.add(to: .main, forMode: .common)
      frameLink = link
    } else if !wanted, let link = frameLink {
      link.invalidate()
      frameLink = nil
    }
  }

  /// Breaks the display link's retain of the player.
  private final class FrameTarget {
    weak var player: NativePlayer?
    init(_ player: NativePlayer) { self.player = player }
    @objc func step() { player?.updateSubtitle(force: false) }
  }

  // MARK: - Surface and Picture in Picture

  public func attach(_ view: NativeVideoSurface, gravity value: AVLayerVideoGravity, inWindow: Bool = false) {
    displayLayer.videoGravity = value
    surface = view
    surfaceInWindow = inWindow
    view.nativeGravity = value
    view.nativePictureSize = pictureSize
    view.showNative(displayLayer)
    if !(pipActive || pipStarting) { makePip() }
    updateSubtitle(force: true)
    if inWindow { surfaceDidEnterWindow() }
    onChange()
  }

  public func surfaceDidEnterWindow() {
    guard surface != nil else { return }
    surfaceInWindow = true
    if pipRestoreCompletion != nil {
      finishPipRestore(true)
    }
    if resumeAfterPipRestore, !(pipActive || pipStarting) {
      resumeAfterPipRestore = false
      if !isPlaying, !ended {
        play()
      }
    }
  }

  public func surfaceDidLeaveWindow() {
    surfaceInWindow = false
  }

  public func finishPipRestore(_ restored: Bool) {
    guard let completion = pipRestoreCompletion else { return }
    pipRestoreCompletion = nil
    if !restored {
      restoringFromPip = false
      resumeAfterPipRestore = false
    }
    completion(restored)
  }

  public func detach(_ view: NativeVideoSurface) {
    guard surface === view else { return }
    // Picture in Picture keeps the layer while it shows.
    if !(pipActive || pipStarting) {
      view.hideNative(displayLayer)
      dropPip()
    }
    surface = nil
    surfaceInWindow = false
    onChange()
  }

  private func makePip() {
    guard pip == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
    let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
    let controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    controller.canStartPictureInPictureAutomaticallyFromInline = autoPip
    pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
      nativeOnMain { self?.onChange() }
    }
    pip = controller
  }

  private func dropPip() {
    pipObservation?.invalidate()
    pipObservation = nil
    pip?.delegate = nil
    pip = nil
  }

  private var pipStartRetries = 0

  public func startPip() {
    guard !(pipActive || pipStarting), surface != nil else { return }
    NativeAudioSessionGate.activate()
    if videoSuspended { resumeVideo() }
    if pip == nil { makePip() }
    if let pip, pip.isPictureInPicturePossible {
      pip.startPictureInPicture()
      return
    }
    retryPipStart(attempt: 0)
  }

  /// Tries to start PiP every 0.25 s for up to 3 s (another app's PiP may still be letting go).
  private func retryPipStart(attempt: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self, !self.disposed, !(self.pipActive || self.pipStarting) else { return }
      if let pip = self.pip, pip.isPictureInPicturePossible {
        pip.startPictureInPicture()
      } else if attempt < 11 {
        self.retryPipStart(attempt: attempt + 1)
      }
    }
  }

  /// Claims the playback session while a video plays with PiP on, so Dovo's PiP wins (owner
  /// 2026-11-25).
  private func claimPipPriority() {
    guard opened, autoPip, isPlaying, !(pipActive || pipStarting) else { return }
    NativeAudioSessionGate.activate()
  }

  public func stopPip() {
    guard pipActive || pipStarting else { return }
    pip?.stopPictureInPicture()
  }

  public func setAutoPip(_ enabled: Bool) {
    autoPip = enabled
    pip?.canStartPictureInPictureAutomaticallyFromInline = enabled
  }

  // MARK: - Background

  private func observeApp() {
    let center = NotificationCenter.default
    appTokens = [
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.enteredBackground()
      },
      center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.enteringForeground()
      },
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.claimPipPriority()
      },
      center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.claimPipPriority()
      },
    ]
  }

  /// Without Picture in Picture the picture can't be drawn in the background: drop the video and
  /// let the sound play on. When iOS may still start PiP by itself, wait a moment for it.
  private func enteredBackground() {
    guard opened, !castHeld, !(pipActive || pipStarting) else { return }
    if isPlaying, autoPip, pip?.isPictureInPicturePossible == true {
      var task = UIBackgroundTaskIdentifier.invalid
      task = UIApplication.shared.beginBackgroundTask(withName: "dovo.native.pip") {
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        guard let self, !self.disposed, !(self.pipActive || self.pipStarting),
              UIApplication.shared.applicationState == .background else { return }
        self.suspendVideo()
      }
      return
    }
    suspendVideo()
  }

  private func suspendVideo() {
    guard !videoSuspended else { return }
    videoSuspended = true
    queue.async {
      self.qVideoOff = true
      self.videoPaths?.reset(showFromNs: .max)
    }
  }

  private func enteringForeground() {
    guard videoSuspended else { return }
    resumeVideo()
  }

  /// The picture again: read from the keyframe before now.
  private func resumeVideo() {
    videoSuspended = false
    queue.async { self.qVideoOff = false }
    let now = currentNs / 1_000_000
    Task { @MainActor in await self.seek(positionMs: now, exact: true) }
  }

  // MARK: - Snapshot

  private static let ciContext = CIContext(options: [.cacheIntermediates: false])

  /// The frame at [atNs] (the playhead when nil) as PNG: decoded with VideoToolbox (or the
  /// software decoder) from the keyframe before it with a second reader, so playback (here or on a
  /// TV) is never disturbed. The software path saves the picture it already shows when it has one.
  @MainActor
  public func snapshot(atNs: Int64? = nil) async -> Data? {
    guard opened, let url, let plan, let video = plan.video else { return nil }
    let target = atNs ?? currentNs
    let shown = videoPipeline?.picture(atNs: target)
    return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        let png: Data?
        if let shown {
          png = Self.png(shown)
        } else {
          png = Self.decodeFrame(url: url, track: video, atNs: target)
        }
        continuation.resume(returning: png)
      }
    }
  }

  /// A thumbnail of the video at [url] (any container the readers know): the frame about a tenth
  /// of the way in (at most 30 s), scaled so its longer side is at most [maxPixels], as HEIC (JPEG
  /// where the device has no HEIC encoder) at near-lossless quality: a fraction of a PNG's size,
  /// as the library's other thumbnails. Runs on the calling thread; nil when no frame could be
  /// decoded.
  public static func thumbnail(url: URL, maxPixels: Int) -> Data? {
    guard let reader = MediaReaders.open(url), let plan = NativeProbe.plan(reader), let video = plan.video else { return nil }
    let duration = max(reader.durationNs, 0)
    let target = min(duration / 10, 30_000_000_000)
    guard let png = decodeFrame(url: url, track: video, atNs: target), maxPixels > 0,
          let image = UIImage(data: png) else { return nil }
    let longest = max(image.size.width, image.size.height)
    let scale = longest > CGFloat(maxPixels) ? CGFloat(maxPixels) / longest : 1
    let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    guard let cg = scaled.cgImage else { return png }
    return compactImage(cg) ?? png
  }

  /// [image] as HEIC at quality 0.8 (visually lossless at thumbnail sizes), else JPEG at 0.85.
  private static func compactImage(_ image: CGImage) -> Data? {
    for (type, quality) in [("public.heic", 0.8), ("public.jpeg", 0.85)] {
      let data = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { continue }
      CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
      if CGImageDestinationFinalize(destination), data.length > 0 { return data as Data }
    }
    return nil
  }

  /// The picture at [target], from the keyframe before it, decoded with a second reader the way
  /// playback decodes it: VideoToolbox for a hardware format, else the software decoder. A format
  /// change on the way (the target lies in another configuration than the track's) switches the
  /// decoder there, as playback does.
  private static func decodeFrame(url: URL, track: MediaTrack, atNs target: Int64) -> Data? {
    guard let reader = MediaReaders.open(url) else { return nil }
    reader.seek(toNs: target, videoTrack: track.number)
    var config = track
    var decoder = snapshotDecoder(track)
    var best: CVPixelBuffer?
    var bestPts = Int64.min
    var first: CVPixelBuffer?
    func take(_ pictures: [NativePicture]) {
      for picture in pictures {
        if first == nil { first = picture.pixels }
        if picture.ptsNs <= target, picture.ptsNs >= bestPts {
          best = picture.pixels
          bestPts = picture.ptsNs
        }
      }
    }
    var started = false
    var count = 0
    while count < 900, let p = reader.nextPacket() {
      guard p.track == track.number else { continue }
      if let next = p.format, !NativeVideoRoute.sameConfiguration(next, config) {
        if let decoder { take(decoder.flush()) }
        config = next
        decoder = snapshotDecoder(next)
        started = false
      }
      if !started {
        guard p.keyframe else { continue }
        started = true
      }
      count += 1
      if p.ptsNs > target + 2_000_000_000 { break }
      guard let decoder else { continue }
      take(decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe))
      // Pictures held back come out with the flush below.
      if p.ptsNs >= target, best != nil { break }
    }
    if let decoder { take(decoder.flush()) }
    return (best ?? first).flatMap(png)
  }

  /// A snapshot's decoder for configuration [t] (nil: nothing decodes it).
  private static func snapshotDecoder(_ t: MediaTrack) -> NativeVideoDecoder? {
    if let format = NativeFormats.video(t) {
      return NativeSnapshotVtDecoder(format: format, keyframePrefix: NativeFormats.mpegSequenceHeader(t))
    }
    return NativeVideoDecoders.make(for: t)
  }

  private static func png(_ pixels: CVPixelBuffer) -> Data? {
    let image = CIImage(cvPixelBuffer: pixels)
    guard let cg = ciContext.createCGImage(image, from: image.extent) else { return nil }
    return UIImage(cgImage: cg).pngData()
  }


  // MARK: - AirPlay hand-off (NativeAirPlayCast)

  /// The open file and what plays of it (nil before it opened or after an error).
  var castSource: (url: URL, plan: NativeProbe.Plan)? {
    // Only a file with a picture goes to the TV (an audio-only one plays on the phone's route).
    guard opened, errorCode == nil, let url, let plan, plan.video != nil else { return nil }
    return (url, plan)
  }

  var wantsPlayback: Bool { wantsPlay }
  var positionMs: Int64 { currentNs / 1_000_000 }
  var selectedAudioTrack: Int? { selectedAudio }
  var selectedSubtitleId: String? { subtitles?.selectedId }
  var frameDurationNs: Int64 { plan?.video?.defaultDurationNs ?? 41_708_333 }
  /// Subtitle files next to the video, for the TV.
  var castSidecars: [NativeHlsTextTrack] { subtitles?.castSidecars ?? [] }

  /// Every subtitle this player shows, as tracks the TV can have burnt in.
  var castBurnTracks: [NativeHlsBurnTrack] { subtitles?.castBurnTracks ?? [] }

  /// The text subtitle index, shared with the cast (its burn-in and WebVTT renditions).
  var castSubtitleIndex: NativeSubtitleIndex? { subtitleIndex }

  /// The TV took over (the player is paused): read nothing, show the card for [routeName] on the
  /// layer (and so in Picture in Picture), and let [remote] answer Picture in Picture's controls.
  func holdForCast(_ remote: NativeCastRemote, routeName: String?) {
    guard opened, !castHeld else { return }
    castHeld = true
    castRemote = remote
    wantsPlay = false
    stalled = false
    synchronizer.rate = 0
    setPumpInterval(playing: false)
    updateFrameLink(animated: false)
    surface?.setNativeSubtitle(nil, force: true)
    let card = Self.castCard(routeName: routeName, aspect: pictureSize)
    let layer = displayLayer, renderer = audioRenderer
    queue.async {
      self.qHeld = true
      self.videoPaths?.reset(showFromNs: .max)
      self.pendingAudio.removeAll()
      layer.flush()
      renderer.flush()
      if let card { layer.enqueue(card) }
    }
    pip?.invalidatePlaybackState()
    onChange()
  }

  /// Keeps the clock on the TV's position and rate while held (Picture in Picture's progress,
  /// snapshots); small drift is left alone so the clock runs smoothly.
  func followCast(positionNs: Int64, rate: Float) {
    guard castHeld else { return }
    let drift = abs(NativeSamples.ns(synchronizer.currentTime()) - positionNs)
    guard drift > 300_000_000 || synchronizer.rate != rate else { return }
    synchronizer.setRate(rate, time: NativeSamples.time(ns: positionNs))
    pip?.invalidatePlaybackState()
  }

  /// The cast is over: reading may go on (the cast then seeks to where the TV was, which replaces
  /// the card with the picture).
  func releaseFromCast() {
    guard castHeld else { return }
    castHeld = false
    castRemote = nil
    synchronizer.rate = 0
    queue.async { self.qHeld = false }
    pip?.invalidatePlaybackState()
  }

  /// The "Playing on <TV>" card: an AirPlay screen glyph and the TV's name on black, in the video's
  /// shape, shown at once whatever the clock says.
  private static func castCard(routeName: String?, aspect: CGSize) -> CMSampleBuffer? {
    let width = 1280
    var height = 720
    if aspect.width > 0, aspect.height > 0 {
      height = min(max(Int((CGFloat(width) * aspect.height / aspect.width).rounded()) & ~1, 480), 1280)
    }
    let attributes: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferCGBitmapContextCompatibilityKey: true,
    ]
    var made: CVPixelBuffer?
    guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                              attributes as CFDictionary, &made) == kCVReturnSuccess, let pixels = made else { return nil }
    CVPixelBufferLockBaseAddress(pixels, [])
    guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else {
      CVPixelBufferUnlockBaseAddress(pixels, [])
      return nil
    }
    let w = CGFloat(width), h = CGFloat(height)
    ctx.setFillColor(UIColor.black.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    // UIKit drawing: top-left origin.
    ctx.translateBy(x: 0, y: h)
    ctx.scaleBy(x: 1, y: -1)
    UIGraphicsPushContext(ctx)
    let unit = min(w, h) / 720
    let grey = UIColor(white: 0.62, alpha: 1)
    // The AirPlay glyph: a screen with a triangle rising into the gap in its lower edge.
    let screen = CGRect(x: w / 2 - 110 * unit, y: h * 0.40 - 120 * unit, width: 220 * unit, height: 140 * unit)
    let outline = UIBezierPath(roundedRect: screen, cornerRadius: 14 * unit)
    outline.lineWidth = 10 * unit
    grey.setStroke()
    outline.stroke()
    UIColor.black.setFill()
    UIBezierPath(rect: CGRect(x: w / 2 - 64 * unit, y: screen.maxY - 12 * unit, width: 128 * unit, height: 24 * unit)).fill()
    let triangle = UIBezierPath()
    triangle.move(to: CGPoint(x: w / 2, y: screen.maxY - 30 * unit))
    triangle.addLine(to: CGPoint(x: w / 2 + 52 * unit, y: screen.maxY + 46 * unit))
    triangle.addLine(to: CGPoint(x: w / 2 - 52 * unit, y: screen.maxY + 46 * unit))
    triangle.close()
    grey.setFill()
    triangle.fill()
    let name = routeName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let title = name.isEmpty ? "Playing on AirPlay" : "Playing on \(name)"
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    style.lineBreakMode = .byTruncatingTail
    let text = NSAttributedString(string: title, attributes: [
      .font: UIFont.systemFont(ofSize: 46 * unit, weight: .semibold),
      .foregroundColor: UIColor.white,
      .paragraphStyle: style,
    ])
    text.draw(with: CGRect(x: 48 * unit, y: screen.maxY + 90 * unit, width: w - 96 * unit, height: 64 * unit),
              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    UIGraphicsPopContext()
    CVPixelBufferUnlockBaseAddress(pixels, [])
    guard let sample = NativeSamples.picture(pixels, ptsNs: 0, durationNs: nil) else { return nil }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                           Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
  }

  // MARK: - State

  public func makeState(playerId: Int64) -> NativePlayerState {
    let status: String
    if errorCode != nil {
      status = "failed"
    } else if loading || !opened {
      status = loading ? "loading" : "idle"
    } else if ended {
      status = "ended"
    } else if stalled || (prerolling && wantsPlay) {
      status = "buffering"
    } else if isPlaying {
      status = "playing"
    } else {
      status = startedOnce ? "paused" : "ready"
    }
    return NativePlayerState(
      playerId: playerId,
      status: status,
      positionMs: currentNs / 1_000_000,
      durationMs: durationNs / 1_000_000,
      bufferedMs: min(bufferedNs, durationNs) / 1_000_000,
      rate: Double(desiredRate),
      volume: settings.volume,
      muted: audioRenderer.isMuted,
      width: Int64(pictureSize.width),
      height: Int64(pictureSize.height),
      isLive: false,
      pipPossible: opened && surface != nil && (pip?.isPictureInPicturePossible ?? false),
      pipActive: pipActive || pipStarting,
      externalPlaybackActive: false,
      externalRouteName: nil,
      tracks: tracks,
      errorCode: errorCode,
      errorMessage: errorMessage,
      info: currentMediaInfo,
      chapters: chapterMsgs.isEmpty ? nil : chapterMsgs
    )
  }

  /// The statistics with the selected audio track's own format.
  private var currentMediaInfo: NativePlayerMediaInfo? {
    guard var info = mediaInfo, let plan else { return mediaInfo }
    if let selected = selectedAudio, let audio = plan.audios.first(where: { $0.track.number == selected })?.track {
      info.audioCodec = NativeMediaNames.codec(id: audio.codecId, codecPrivate: audio.codecPrivate)
      info.audioChannels = NativeMediaNames.channels(audio.channels)
      info.audioSampleRate = audio.sampleRate > 0 ? Int64(audio.sampleRate) : nil
    }
    lock.lock()
    let video = videoRate.kbps, audio = audioRate.kbps
    lock.unlock()
    if let video, info.videoCodec != nil { info.videoBitrateKbps = video.rounded() }
    if let audio, info.audioCodec != nil { info.audioBitrateKbps = audio.rounded() }
    return info
  }

  /// The developer trace of what opened and the path the video takes.
  private static func traceOpen(_ plan: NativeProbe.Plan, route: NativeVideoRoute?) {
    if let v = plan.video {
      NativeTrace.log("open video #\(v.number) \(v.codecId) \(v.width)x\(v.height) "
        + "display=\(v.displayWidth ?? 0)x\(v.displayHeight ?? 0) frameNs=\(v.defaultDurationNs ?? 0) "
        + "interlaced=\(v.interlaced) bitDepth=\(v.bitDepth ?? 0) colour m=\(v.colour.matrix ?? -1) "
        + "t=\(v.colour.transfer ?? -1) p=\(v.colour.primaries ?? -1) dv=\(v.dolbyVision?.type ?? "none") "
        + "stripped=\(v.strippedHeader?.count ?? 0) private=\(NativeTrace.hex(v.codecPrivate, 48))")
    }
    for a in plan.audios { NativeTrace.log("open audio #\(a.track.number) \(a.track.codecId) \(a.track.channels)ch") }
    switch route {
    case .layer(let format)?:
      NativeTrace.log("route: compressed frames to the display layer, subtype \(NativeTrace.fourCC(CMFormatDescriptionGetMediaSubType(format)))")
    case .pipeline(let decoder)?: NativeTrace.log("route: picture pipeline, \(type(of: decoder))")
    case nil: NativeTrace.log("route: none (audio only)")
    }
  }

  /// The file's formats as plain names, and how the engine decodes its video.
  private static func mediaInfo(reader: MediaReader, plan: NativeProbe.Plan, route: NativeVideoRoute?,
                                bytes: Int64) -> NativePlayerMediaInfo {
    let video = plan.video
    let audio = (plan.audios.first { $0.track.isDefault } ?? plan.audios.first)?.track
    let decoder: String?
    switch route {
    case .layer?: decoder = "Hardware (VideoToolbox)"
    case .pipeline(let d)?: decoder = d is NativeHardwareVideoDecoder ? "Hardware (VideoToolbox) + GPU" : "Software (Dovo)"
    case nil: decoder = nil
    }
    let seconds = Double(reader.durationNs) / 1e9
    let totalKbps = seconds > 0 && bytes > 0 ? Double(bytes) * 8 / seconds / 1000 : 0
    let fps = video?.defaultDurationNs.map { $0 > 0 ? 1e9 / Double($0) : 0 } ?? 0
    return NativePlayerMediaInfo(
      container: NativeMediaNames.container(reader.container),
      videoCodec: video.map { NativeMediaNames.codec(id: $0.codecId) },
      audioCodec: audio.map { NativeMediaNames.codec(id: $0.codecId, codecPrivate: $0.codecPrivate) },
      audioChannels: audio.flatMap { NativeMediaNames.channels($0.channels) },
      audioSampleRate: audio.flatMap { $0.sampleRate > 0 ? Int64($0.sampleRate) : nil },
      colorSpace: NativeMediaNames.matrix(video?.colour.matrix),
      primaries: NativeMediaNames.primaries(video?.colour.primaries),
      // Only what the file says: an unknown value shows as unknown, never a guess.
      transfer: NativeMediaNames.transfer(video?.colour.transfer),
      bitDepth: video?.bitDepth.map { "\($0)-bit" },
      decoder: decoder,
      fps: (fps * 1000).rounded() / 1000,
      // The file's average over its length until the packets read measure the stream's own rate.
      videoBitrateKbps: video == nil ? 0 : totalKbps.rounded(),
      audioBitrateKbps: 0,
      droppedFrames: 0
    )
  }

  // MARK: - Dispose

  /// Stops reading and lets go of the renderers and the surface (no state after this).
  public func dispose() {
    if let decodeFailureObserver { NotificationCenter.default.removeObserver(decodeFailureObserver) }
    guard !disposed else { return }
    disposed = true
    finishPipRestore(false)
    resumeAfterPipRestore = false
    pausedBeforeReady = true
    timelineReader = nil
    subtitleIndex?.cancel()
    wantsPlay = false
    tick?.invalidate()
    tick = nil
    frameLink?.invalidate()
    frameLink = nil
    synchronizer.rate = 0
    if pipActive || pipStarting { pip?.stopPictureInPicture() }
    dropPip()
    for token in appTokens { NotificationCenter.default.removeObserver(token) }
    appTokens = []
    surface?.hideNative(displayLayer)
    surface = nil
    let layer = displayLayer
    let renderer = audioRenderer
    let sync = synchronizer
    queue.async {
      self.qRunning = false
      self.pumpTimer?.cancel()
      self.pumpTimer = nil
      self.demuxer = nil
      self.qDecoder = nil
      self.videoPaths?.reset(showFromNs: .max)
      self.pendingAudio.removeAll()
      layer.flushAndRemoveImage()
      renderer.flush()
      sync.removeRenderer(layer, at: .zero, completionHandler: nil)
      sync.removeRenderer(renderer, at: .zero, completionHandler: nil)
    }
  }
}

// MARK: - Picture in Picture

extension NativePlayer: AVPictureInPictureControllerDelegate {
  public func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = true
    if videoSuspended { resumeVideo() }
    onChange()
  }

  public func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = false
    pipActive = true
    onChange()
  }

  public func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  failedToStartPictureInPictureWithError error: Error) {
    pipStarting = false
    pipActive = false
    onChange()
    // Another app may have held PiP: claim the session and try again, twice at most.
    guard pipStartRetries < 2 else { pipStartRetries = 0; return }
    pipStartRetries += 1
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, !self.disposed else { return }
      NativeAudioSessionGate.activate()
      self.startPip()
    }
  }

  public func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = false
    pipActive = false
    let wasRestoring = restoringFromPip
    restoringFromPip = false
    if surface == nil {
      dropPip()
      if !wasRestoring {
        resumeAfterPipRestore = false
        pause()
      }
    } else {
      if wasRestoring && resumeAfterPipRestore && !isPlaying && !ended {
        play()
      }
      resumeAfterPipRestore = false
      if pip == nil { makePip() }
    }
    onChange()
  }

  public func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    restoringFromPip = true
    resumeAfterPipRestore = isPlaying || wantsPlay
    if surface != nil && surfaceInWindow {
      completionHandler(true)
      return
    }
    finishPipRestore(false)
    pipRestoreCompletion = completionHandler
    onRestorePip()
  }
}

extension NativePlayer: AVPictureInPictureSampleBufferPlaybackDelegate {
  public func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    if let remote = castRemote { return playing ? remote.play() : remote.pause() }
    if !playing && restoringFromPip { return }
    if playing { play() } else { pause() }
  }

  public func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    CMTimeRange(start: .zero, duration: NativeSamples.time(ns: max(durationNs, 1)))
  }

  public func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    if let remote = castRemote { return !remote.isPlayingOnTV }
    return !isPlaying
  }

  public func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

  public func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                  completion completionHandler: @escaping () -> Void) {
    if let remote = castRemote { return remote.skip(byMs: Int64(skipInterval.seconds * 1000), completion: completionHandler) }
    let target = currentNs / 1_000_000 + Int64(skipInterval.seconds * 1000)
    Task { @MainActor in
      await self.seek(positionMs: max(0, target), exact: false)
      completionHandler()
    }
  }
}

/// What Picture in Picture's controls drive while an AirPlay cast holds the player.
protocol NativeCastRemote: AnyObject {
  var isPlayingOnTV: Bool { get }
  func play()
  func pause()
  func skip(byMs ms: Int64, completion: @escaping () -> Void)
}

/// Why a disc didn't open, handed from the demux queue to the main thread through the open's
/// continuation (written before it resumes, read after).
private final class DiscFailureBox: @unchecked Sendable {
  var value: DiscError?
}

/// A stream's bitrate measured from its packets: the bytes of the last [windowNs] of media over the
/// time they cover. Packets arrive in decode order, so the span runs from the earliest presentation
/// time in the window to the latest end. After a seek the previous stretch's rate stands until the
/// new one has covered [minimumNs].
struct NativeBitrateMeter {
  private static let windowNs: Int64 = 10_000_000_000
  private static let minimumNs: Int64 = 1_000_000_000
  /// One second of media each: (start, bytes, end). Few entries however small the packets.
  private var buckets: [(startNs: Int64, bytes: Int, endNs: Int64)] = []
  private var held: Double?

  /// The measured rate in kbit/s, nil before a second of media.
  var kbps: Double? {
    guard let first = buckets.first, let last = buckets.last else { return held }
    let start = buckets.reduce(first.startNs) { min($0, $1.startNs) }
    let end = buckets.reduce(last.endNs) { max($0, $1.endNs) }
    let span = end - start
    guard span >= Self.minimumNs else { return held }
    let bytes = buckets.reduce(0) { $0 + $1.bytes }
    return Double(bytes) * 8 / (Double(span) / 1e9) / 1000
  }

  mutating func add(bytes: Int, ptsNs: Int64, durationNs: Int64?) {
    let end = ptsNs + max(0, durationNs ?? 0)
    if var last = buckets.last, ptsNs >= last.startNs - Self.minimumNs, ptsNs < last.startNs + Self.minimumNs {
      last.bytes += bytes
      last.startNs = min(last.startNs, ptsNs)
      last.endNs = max(last.endNs, end)
      buckets[buckets.count - 1] = last
    } else {
      buckets.append((ptsNs, bytes, max(end, ptsNs)))
    }
    // Keep the newest [windowNs].
    if let newest = buckets.last?.endNs {
      while buckets.count > 1, newest - buckets[0].endNs > Self.windowNs { buckets.removeFirst() }
    }
  }

  /// A new contiguous stretch (a seek): the rate so far stands until the new stretch measures one.
  mutating func restart() {
    if let rate = kbps { held = rate }
    buckets.removeAll()
  }
}
