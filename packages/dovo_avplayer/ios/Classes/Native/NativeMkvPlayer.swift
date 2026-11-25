// OWNER: NAT-01
//
// The native engine's player (docs/v1.2/player/NATIVE_ENGINE.md): Dovo's own container readers
// (Matroska, MPEG-TS, AVI, FLV, Ogg, ASF) feed Apple's renderers, so playback costs what AVPlayer
// costs.
//
// - Bytes: a local file or an http(s) link (range requests read ahead; playback waits while the
//   link catches up, reported as buffering).
// - Video: AVSampleBufferDisplayLayer decodes H.264 / HEVC / Dolby Vision on the media engine and
//   composes the picture (HDR included) with no CPU copy. It is also Picture in Picture's source.
// - Audio: AVSampleBufferAudioRenderer takes AAC / AC3 / E-AC3 / MP3 compressed; FLAC, Opus and
//   ALAC are decoded to PCM first (NativeAudioDecoder).
// - Clock: one AVSampleBufferRenderSynchronizer drives both (play, pause, rate, seek).
// - Reading: a serial demux queue reads about a second ahead on a 25 ms pump (slower while paused);
//   a seek flushes both renderers, jumps to the cue before the target and decodes from that keyframe
//   with the frames before the target marked "do not display".
// - Subtitles: SRT, SSA/ASS (Dovo's CoreText renderer, attached fonts) and PGS pictures, plus
//   subtitle files next to a local file, drawn above the picture by the surface.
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

extension NativeMkvProbe {
  /// `canPlay` for a candidate, read on a background queue.
  static func probe(_ url: URL) async -> AvCanPlayResult {
    await withCheckedContinuation { (continuation: CheckedContinuation<AvCanPlayResult, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        guard let demuxer = MediaReaders.open(url) else {
          continuation.resume(returning: AvCanPlayResult(playable: false, hasVideo: false, hasAudio: false,
                                                         reason: "native: container not readable"))
          return
        }
        guard let plan = plan(demuxer) else {
          continuation.resume(returning: AvCanPlayResult(playable: false, hasVideo: true, hasAudio: true,
                                                         reason: "native: codec not supported"))
          return
        }
        continuation.resume(returning: AvCanPlayResult(playable: true, hasVideo: true,
                                                       hasAudio: !plan.audios.isEmpty, reason: nil))
      }
    }
  }
}

final class NativeMkvPlayer: NSObject {
  private let onChange: () -> Void

  // Main-thread state.
  private var plan: NativeMkvProbe.Plan?
  private var subtitles: NativeSubtitles?
  private var url: URL?
  private var loading = false
  private var opened = false
  private var ended = false
  private var stalled = false
  private var startedOnce = false
  private var wantsPlay = false
  private var errorCode: String?
  private var errorMessage: String?
  private var desiredRate: Float = 1
  private var durationNs: Int64 = 0
  private var pictureSize: CGSize = .zero
  private var selectedAudio: Int?
  private weak var surface: AvPlayerLayerView?
  private var pip: AVPictureInPictureController?
  private var pipObservation: NSKeyValueObservation?
  private var pipActive = false
  private var pipStarting = false
  private var autoPip = true
  private var videoSuspended = false
  private var tick: Timer?
  private var frameLink: CADisplayLink?
  private var tickCount = 0
  private var appTokens: [NSObjectProtocol] = []
  private var disposed = false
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
  private var qVideoFormat: CMVideoFormatDescription?
  private var qVideoFrameNs: Int64 = 41_708_333
  private var qAudioTrack: Int?
  private var qAudio: NativeFormats.Audio?
  private var qDecoder: NativePcmDecoder?
  private var qVideoOff = false
  private var qHeld = false
  private var pendingVideo: [CMSampleBuffer] = []
  private var pendingAudio: [CMSampleBuffer] = []
  private var eof = false
  private var dropBeforeNs: Int64 = 0
  private var needKeyframe = true
  private var lastEndNs: Int64 = 0

  // Shared between the queue and the main thread.
  private let lock = NSLock()
  private var sharedEndNs: Int64?
  private var sharedBufferedNs: Int64 = 0

  /// How far ahead the queue reads (by time, so tiny packets like TrueHD's 1/1200 s ones and big
  /// ones alike), and a count cap that keeps memory bounded.
  private static let maxPendingNs: Int64 = 3_000_000_000
  private static let maxPendingCount = 6000
  /// Playback waits when less than this is read ahead (links), and resumes with [resumeAheadNs].
  private static let stallAheadNs: Int64 = 250_000_000
  private static let resumeAheadNs: Int64 = 2_000_000_000

  init(onChange: @escaping () -> Void) {
    self.onChange = onChange
    super.init()
    displayLayer.videoGravity = .resizeAspect
    displayLayer.backgroundColor = UIColor.black.cgColor
    audioRenderer.audioTimePitchAlgorithm = .timeDomain
    observeApp()
  }

  // MARK: - Opening

  /// Opens [url]; false when the engine can't play it (the session then reports `unsupported` and
  /// the hybrid hands the file to libmpv).
  @MainActor
  func open(_ request: AvOpenRequest, url: URL) async -> Bool {
    self.url = url
    loading = true
    onChange()
    let made: (MediaReader, NativeMkvProbe.Plan, NativeSubtitles)? = await withCheckedContinuation { continuation in
      queue.async {
        guard let demuxer = MediaReaders.open(url), let plan = NativeMkvProbe.plan(demuxer) else {
          continuation.resume(returning: nil)
          return
        }
        let subtitles = NativeSubtitles(embedded: demuxer.tracks, attachments: demuxer.attachments, mediaURL: url)
        continuation.resume(returning: (demuxer, plan, subtitles))
      }
    }
    guard !disposed else { return false }
    loading = false
    guard let (demuxer, plan, subtitles) = made else { return false }
    self.plan = plan
    self.subtitles = subtitles
    subtitles.select(subtitles.defaultTrackId)
    durationNs = demuxer.durationNs
    pictureSize = NativeFormats.displaySize(plan.video)
    surface?.nativePictureSize = pictureSize
    let audio = plan.audios.first { $0.track.isDefault } ?? plan.audios.first
    selectedAudio = audio?.track.number
    desiredRate = Self.clampRate(Float(request.rate))
    audioRenderer.volume = Float(min(max(request.volume, 0), 1))
    audioRenderer.isMuted = request.muted
    synchronizer.addRenderer(displayLayer)
    if audio != nil { synchronizer.addRenderer(audioRenderer) }
    let startNs = max(0, request.startMs ?? 0) * 1_000_000
    await onQueue {
      self.demuxer = demuxer
      self.qVideoTrack = plan.video.number
      self.qVideoFormat = plan.videoFormat
      self.qVideoFrameNs = plan.video.defaultDurationNs ?? 41_708_333
      self.setAudio(audio?.track.number, audio?.format)
      self.qRunning = true
      self.restart(atNs: startNs)
      self.startPumping()
    }
    synchronizer.setRate(0, time: NativeSamples.time(ns: startNs))
    opened = true
    startTick()
    if request.autoplay { play() }
    onChange()
    return true
  }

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
    qAudioTrack = track
    qAudio = format
    qDecoder = format.flatMap { $0.passthrough == nil ? $0.makeDecoder() : nil }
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
    displayLayer.flush()
    audioRenderer.flush()
    qDecoder?.reset()
    pendingVideo.removeAll()
    pendingAudio.removeAll()
    eof = false
    lastEndNs = ns
    lock.lock()
    sharedEndNs = nil
    sharedBufferedNs = ns
    lock.unlock()
    subtitles?.clearEmbedded()
    dropBeforeNs = ns
    needKeyframe = true
    demuxer?.seek(toNs: ns, videoTrack: qVideoTrack)
    pump()
  }

  private func pump() {
    guard qRunning, !qHeld, let demuxer else { return }
    drain()
    var reads = 0
    while !eof, reads < 2000, Self.room(pendingVideo), Self.room(pendingAudio) {
      let videoWants = !qVideoOff && displayLayer.isReadyForMoreMediaData
      let audioWants = qAudio != nil && audioRenderer.isReadyForMoreMediaData
      if !videoWants && !audioWants { break }
      guard let packet = demuxer.nextPacket() else {
        eof = true
        break
      }
      reads += 1
      route(packet)
      drain()
    }
    lock.lock()
    sharedBufferedNs = lastEndNs
    if eof { sharedEndNs = lastEndNs }
    lock.unlock()
  }

  /// Whether [queue] may take more: under [maxPendingNs] of media and [maxPendingCount] buffers.
  private static func room(_ queue: [CMSampleBuffer]) -> Bool {
    guard let first = queue.first, let last = queue.last else { return true }
    guard queue.count < maxPendingCount else { return false }
    let span = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(last)) - NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(first))
    return span < maxPendingNs
  }

  private func drain() {
    while let frame = pendingVideo.first, displayLayer.isReadyForMoreMediaData {
      displayLayer.enqueue(frame)
      pendingVideo.removeFirst()
    }
    while let frame = pendingAudio.first, audioRenderer.isReadyForMoreMediaData {
      audioRenderer.enqueue(frame)
      pendingAudio.removeFirst()
    }
  }

  private func route(_ p: MediaPacket) {
    if p.track == qVideoTrack {
      lastEndNs = max(lastEndNs, p.ptsNs + (p.durationNs ?? qVideoFrameNs))
      guard !qVideoOff, let format = qVideoFormat else { return }
      if needKeyframe {
        guard p.keyframe else { return }
        needKeyframe = false
      }
      if let sample = NativeSamples.video(p.data, format: format, ptsNs: p.ptsNs, durationNs: p.durationNs,
                                          keyframe: p.keyframe, hidden: p.ptsNs < dropBeforeNs) {
        pendingVideo.append(sample)
      }
    } else if p.track == qAudioTrack, let audio = qAudio {
      let pts = p.ptsNs - audio.delayNs
      let end = pts + audio.frameNs
      lastEndNs = max(lastEndNs, end)
      guard end > dropBeforeNs else { return }
      let sample = qDecoder.map { $0.decode(p.data, ptsNs: pts) }
        ?? audio.passthrough.flatMap { NativeSamples.audio(p.data, format: $0, ptsNs: pts) }
      if let sample { pendingAudio.append(sample) }
    } else if p.track == subtitles?.selectedEmbeddedTrack {
      subtitles?.ingest(p)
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

  func play() {
    wantsPlay = true
    guard opened, errorCode == nil else { return }
    AvAudioSessionGate.activate()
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
    if !stalled { synchronizer.rate = desiredRate }
    setPumpInterval(playing: true)
    updateFrameLink()
    pip?.invalidatePlaybackState()
    onChange()
  }

  func pause() {
    wantsPlay = false
    stalled = false
    synchronizer.rate = 0
    setPumpInterval(playing: false)
    updateFrameLink()
    pip?.invalidatePlaybackState()
    onChange()
  }

  @MainActor
  func seek(positionMs: Int64, exact: Bool) async {
    guard opened else { return }
    seekGeneration += 1
    let gen = seekGeneration
    var target = max(0, positionMs) * 1_000_000
    if durationNs > 0 { target = min(target, max(0, durationNs - 1_000_000)) }
    let resume = wantsPlay
    ended = false
    synchronizer.setRate(0, time: NativeSamples.time(ns: target))
    let ns = target
    await onQueue { self.restart(atNs: ns) }
    guard gen == seekGeneration, !disposed else { return }
    synchronizer.setRate(resume && !stalled ? desiredRate : 0, time: NativeSamples.time(ns: target))
    updateSubtitle(force: true)
    pip?.invalidatePlaybackState()
    onChange()
  }

  func setRate(_ rate: Double) {
    desiredRate = Self.clampRate(Float(rate))
    if isPlaying { synchronizer.rate = desiredRate }
    onChange()
  }

  func setVolume(_ volume: Double) {
    audioRenderer.volume = Float(min(max(volume, 0), 1))
    onChange()
  }

  func setMuted(_ muted: Bool) {
    audioRenderer.isMuted = muted
    onChange()
  }

  func setGravity(_ value: AVLayerVideoGravity) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    displayLayer.videoGravity = value
    CATransaction.commit()
    surface?.nativeGravity = value
    updateSubtitle(force: true)
  }

  func stepFrames(_ count: Int64) {
    guard opened, count != 0, let plan else { return }
    pause()
    let frame = plan.video.defaultDurationNs ?? 41_708_333
    let target = currentNs + Int64(max(min(count, 1000), -1000)) * frame
    Task { @MainActor in await self.seek(positionMs: max(0, target) / 1_000_000, exact: true) }
  }

  // MARK: - Tracks

  func selectTrack(kind: String, trackId: String?) {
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

  private var tracks: [AvTrackMsg] {
    guard let plan else { return [] }
    var out = [AvTrackMsg(id: "v\(plan.video.number)", kind: "video", selected: true, title: plan.video.name,
                          language: plan.video.language)]
    for (track, _) in plan.audios {
      out.append(AvTrackMsg(id: "a\(track.number)", kind: "audio", selected: track.number == selectedAudio,
                            title: track.name, language: track.language))
    }
    let selected = subtitles?.selectedId
    for track in subtitles?.tracks ?? [] {
      out.append(AvTrackMsg(id: track.id, kind: "subtitle", selected: track.id == selected, title: track.title,
                            language: track.language))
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
    if frameLink == nil { updateSubtitle(force: false) }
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
        synchronizer.rate = desiredRate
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
    let image = subtitles.image(atNs: currentNs, size: surface.nativeSubtitlePixelSize)
    surface.setNativeSubtitle(image?.image, force: force)
    let animated = image?.animated ?? false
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
    weak var player: NativeMkvPlayer?
    init(_ player: NativeMkvPlayer) { self.player = player }
    @objc func step() { player?.updateSubtitle(force: false) }
  }

  // MARK: - Surface and Picture in Picture

  func attach(_ view: AvPlayerLayerView, gravity value: AVLayerVideoGravity) {
    displayLayer.videoGravity = value
    surface = view
    view.nativeGravity = value
    view.nativePictureSize = pictureSize
    view.showNative(displayLayer)
    if !(pipActive || pipStarting) { makePip() }
    updateSubtitle(force: true)
    onChange()
  }

  func detach(_ view: AvPlayerLayerView) {
    guard surface === view else { return }
    // Picture in Picture keeps the layer while it shows.
    if !(pipActive || pipStarting) {
      view.hideNative(displayLayer)
      dropPip()
    }
    surface = nil
    onChange()
  }

  private func makePip() {
    guard pip == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
    let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
    let controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    controller.canStartPictureInPictureAutomaticallyFromInline = autoPip
    pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
      avOnMain { self?.onChange() }
    }
    pip = controller
  }

  private func dropPip() {
    pipObservation?.invalidate()
    pipObservation = nil
    pip?.delegate = nil
    pip = nil
  }

  func startPip() {
    guard !(pipActive || pipStarting), surface != nil else { return }
    AvAudioSessionGate.activate()
    if videoSuspended { resumeVideo() }
    if pip == nil { makePip() }
    if let pip, pip.isPictureInPicturePossible {
      pip.startPictureInPicture()
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self, !self.disposed, !(self.pipActive || self.pipStarting) else { return }
      if let pip = self.pip, pip.isPictureInPicturePossible { pip.startPictureInPicture() }
    }
  }

  func stopPip() {
    guard pipActive || pipStarting else { return }
    pip?.stopPictureInPicture()
  }

  func setAutoPip(_ enabled: Bool) {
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
      self.pendingVideo.removeAll()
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

  /// The frame at [atNs] (the playhead when nil) as PNG: decoded with VideoToolbox from the
  /// keyframe before it with a second reader, so playback (here or on a TV) is never disturbed.
  @MainActor
  func snapshot(atNs: Int64? = nil) async -> Data? {
    guard opened, let url, let plan else { return nil }
    let target = atNs ?? currentNs
    let track = plan.video.number
    let format = plan.videoFormat
    return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: Self.decodeFrame(url: url, track: track, format: format, atNs: target))
      }
    }
  }

  private static func decodeFrame(url: URL, track: Int, format: CMVideoFormatDescription, atNs target: Int64) -> Data? {
    guard let reader = MediaReaders.open(url) else { return nil }
    reader.seek(toNs: target, videoTrack: track)
    var session: VTDecompressionSession?
    let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
    guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                       decoderSpecification: nil, imageBufferAttributes: attributes,
                                       outputCallback: nil, decompressionSessionOut: &session) == noErr,
          let session else { return nil }
    defer { VTDecompressionSessionInvalidate(session) }
    var best: CVPixelBuffer?
    var bestPts = Int64.min
    var first: CVPixelBuffer?
    var started = false
    var count = 0
    while count < 900, let p = reader.nextPacket() {
      guard p.track == track else { continue }
      if !started {
        guard p.keyframe else { continue }
        started = true
      }
      count += 1
      if p.ptsNs > target + 2_000_000_000 { break }
      guard let sample = NativeSamples.video(p.data, format: format, ptsNs: p.ptsNs, durationNs: p.durationNs,
                                             keyframe: p.keyframe) else { continue }
      VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
        status, _, image, pts, _ in
        guard status == noErr, let image else { return }
        let ns = NativeSamples.ns(pts)
        if first == nil { first = image }
        if ns <= target, ns >= bestPts {
          best = image
          bestPts = ns
        }
      }
      if p.ptsNs >= target, best != nil { break }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    guard let pixels = best ?? first else { return nil }
    let image = CIImage(cvPixelBuffer: pixels)
    guard let cg = ciContext.createCGImage(image, from: image.extent) else { return nil }
    return UIImage(cgImage: cg).pngData()
  }

  // MARK: - AirPlay hand-off (NativeAirPlayCast)

  /// The open file and what plays of it (nil before it opened or after an error).
  var castSource: (url: URL, plan: NativeMkvProbe.Plan)? {
    guard opened, errorCode == nil, let url, let plan else { return nil }
    return (url, plan)
  }

  var wantsPlayback: Bool { wantsPlay }
  var positionMs: Int64 { currentNs / 1_000_000 }
  var selectedAudioTrack: Int? { selectedAudio }
  var selectedSubtitleId: String? { subtitles?.selectedId }
  var frameDurationNs: Int64 { plan?.video.defaultDurationNs ?? 41_708_333 }
  /// Subtitle files next to the video, for the TV.
  var castSidecars: [NativeHlsTextTrack] { subtitles?.castSidecars ?? [] }

  /// Whether subtitle [id] is a picture subtitle (burnt in on the TV).
  func isPictureSubtitle(_ id: String?) -> Bool {
    guard let id else { return false }
    return subtitles?.tracks.first { $0.id == id }?.kind == .pgs
  }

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
      self.pendingVideo.removeAll()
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

  func makeState(playerId: Int64) -> AvStateMsg {
    let status: String
    if errorCode != nil {
      status = "failed"
    } else if loading || !opened {
      status = loading ? "loading" : "idle"
    } else if ended {
      status = "ended"
    } else if stalled {
      status = "buffering"
    } else if isPlaying {
      status = "playing"
    } else {
      status = startedOnce ? "paused" : "ready"
    }
    return AvStateMsg(
      playerId: playerId,
      status: status,
      positionMs: currentNs / 1_000_000,
      durationMs: durationNs / 1_000_000,
      bufferedMs: min(bufferedNs, durationNs) / 1_000_000,
      rate: Double(desiredRate),
      volume: Double(audioRenderer.volume),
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
      errorMessage: errorMessage
    )
  }

  // MARK: - Dispose

  /// Stops reading and lets go of the renderers and the surface (no state after this).
  func dispose() {
    guard !disposed else { return }
    disposed = true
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
      self.pendingVideo.removeAll()
      self.pendingAudio.removeAll()
      layer.flushAndRemoveImage()
      renderer.flush()
      sync.removeRenderer(layer, at: .zero, completionHandler: nil)
      sync.removeRenderer(renderer, at: .zero, completionHandler: nil)
    }
  }
}

// MARK: - Picture in Picture

extension NativeMkvPlayer: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = true
    if videoSuspended { resumeVideo() }
    onChange()
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = false
    pipActive = true
    onChange()
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  failedToStartPictureInPictureWithError error: Error) {
    pipStarting = false
    pipActive = false
    onChange()
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = false
    pipActive = false
    if surface == nil { dropPip() }
    onChange()
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }
}

extension NativeMkvPlayer: AVPictureInPictureSampleBufferPlaybackDelegate {
  func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    if let remote = castRemote { return playing ? remote.play() : remote.pause() }
    if playing { play() } else { pause() }
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    CMTimeRange(start: .zero, duration: NativeSamples.time(ns: max(durationNs, 1)))
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    if let remote = castRemote { return !remote.isPlayingOnTV }
    return !isPlaying
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

  func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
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
