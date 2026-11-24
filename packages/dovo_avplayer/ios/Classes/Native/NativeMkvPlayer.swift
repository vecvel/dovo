// OWNER: NAT-01
//
// The native engine's player (docs/v1.2/player/NATIVE_ENGINE.md, phase 1): Dovo's Matroska reader
// feeds compressed frames to Apple's renderers, so playback costs what AVPlayer costs.
//
// - Video: AVSampleBufferDisplayLayer decodes H.264 / HEVC on the media engine and composes the
//   picture with no CPU copy. It is also Picture in Picture's source (iOS 15 content source).
// - Audio: AVSampleBufferAudioRenderer decodes AAC / AC3 / E-AC3 / MP3 with AudioToolbox.
// - Clock: one AVSampleBufferRenderSynchronizer drives both (play, pause, rate, seek).
// - Reading: a serial demux queue reads ahead about a second of frames on a 25 ms pump (slower
//   while paused); a seek flushes both renderers, jumps to the cue before the target and decodes
//   from that keyframe with the frames before the target marked "do not display".
// - Subtitles: SRT and the text of SSA/ASS lines, drawn by the surface above the picture.
// - Background: with Picture in Picture the picture keeps going; without it the video is dropped
//   and only the sound plays, then the picture comes back with an exact seek on return.
//
// Control calls arrive on the main thread; everything the demux queue owns is touched only there.
// Nothing is logged, least of all a path, a title or a track name (rule 30).

import AVFoundation
import AVKit
import CoreImage
import UIKit
import VideoToolbox

/// Whether the native engine plays a local file, and what it would play.
enum NativeMkvProbe {
  static let extensions: Set<String> = ["mkv", "webm"]

  static func isCandidate(_ url: URL) -> Bool {
    url.isFileURL && extensions.contains(url.pathExtension.lowercased())
  }

  struct Plan {
    let video: MkvTrack
    let videoFormat: CMVideoFormatDescription
    let audios: [(track: MkvTrack, format: NativeFormats.Audio)]
    let subtitles: [MkvTrack]
  }

  /// What [demuxer] plays natively: a hardware-decodable video and only playable audio tracks
  /// (a file with one audio track the engine can't play stays with libmpv, so none is lost).
  static func plan(_ demuxer: MkvDemuxer) -> Plan? {
    let videos = demuxer.tracks.filter { $0.kind == .video && $0.isEnabled }
    guard let video = videos.first(where: { $0.isDefault }) ?? videos.first,
          let videoFormat = NativeFormats.video(video) else { return nil }
    var audios: [(track: MkvTrack, format: NativeFormats.Audio)] = []
    for track in demuxer.tracks where track.kind == .audio && track.isEnabled {
      guard let format = NativeFormats.audio(track) else { return nil }
      audios.append((track, format))
    }
    let subtitles = demuxer.tracks.filter { NativeFormats.isSubtitle($0) && $0.isEnabled }
    return Plan(video: video, videoFormat: videoFormat, audios: audios, subtitles: subtitles)
  }

  /// `canPlay` for a candidate file, read on a background queue.
  static func probe(_ url: URL) async -> AvCanPlayResult {
    await withCheckedContinuation { (continuation: CheckedContinuation<AvCanPlayResult, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        guard let demuxer = MkvDemuxer(url: url) else {
          continuation.resume(returning: AvCanPlayResult(playable: false, hasVideo: false, hasAudio: false,
                                                         reason: "native: not matroska"))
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

/// One subtitle line with its time.
private struct NativeCue {
  let startNs: Int64
  let endNs: Int64
  let text: String
}

final class NativeMkvPlayer: NSObject {
  private let onChange: () -> Void

  // Main-thread state.
  private var plan: NativeMkvProbe.Plan?
  private var url: URL?
  private var loading = false
  private var opened = false
  private var ended = false
  private var startedOnce = false
  private var wantsPlay = false
  private var errorCode: String?
  private var errorMessage: String?
  private var desiredRate: Float = 1
  private var durationNs: Int64 = 0
  private var pictureSize: CGSize = .zero
  private var selectedAudio: Int?
  private var selectedSubtitle: Int?
  private var gravity: AVLayerVideoGravity = .resizeAspect
  private weak var surface: AvPlayerLayerView?
  private var pip: AVPictureInPictureController?
  private var pipObservation: NSKeyValueObservation?
  private var pipActive = false
  private var pipStarting = false
  private(set) var autoPip = true
  private var videoSuspended = false
  private var tick: Timer?
  private var tickCount = 0
  private var appTokens: [NSObjectProtocol] = []
  private var disposed = false
  private var seekGeneration = 0
  private var recoveries = 0

  // Renderers (safe to use from the demux queue).
  private let displayLayer = AVSampleBufferDisplayLayer()
  private let audioRenderer = AVSampleBufferAudioRenderer()
  private let synchronizer = AVSampleBufferRenderSynchronizer()

  // Demux queue state.
  private let queue = DispatchQueue(label: "dovo.native.demux", qos: .userInitiated)
  private var pumpTimer: DispatchSourceTimer?
  private var demuxer: MkvDemuxer?
  private var qRunning = false
  private var qVideoTrack = 0
  private var qVideoFormat: CMVideoFormatDescription?
  private var qVideoFrameNs: Int64 = 41_708_333
  private var qAudioTrack: Int?
  private var qAudio: NativeFormats.Audio?
  private var qSubtitleTrack: Int?
  private var qSubtitleAss = false
  private var qVideoOff = false
  private var pendingVideo: [CMSampleBuffer] = []
  private var pendingAudio: [CMSampleBuffer] = []
  private var eof = false
  private var dropBeforeNs: Int64 = 0
  private var needKeyframe = true
  private var lastEndNs: Int64 = 0

  // Shared between the queue and the main thread.
  private let lock = NSLock()
  private var sharedEndNs: Int64?
  private var cues: [NativeCue] = []

  private static let maxPendingVideo = 48
  private static let maxPendingAudio = 160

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
    let opened: (MkvDemuxer, NativeMkvProbe.Plan)? = await withCheckedContinuation { continuation in
      queue.async {
        guard let demuxer = MkvDemuxer(url: url), let plan = NativeMkvProbe.plan(demuxer) else {
          continuation.resume(returning: nil)
          return
        }
        continuation.resume(returning: (demuxer, plan))
      }
    }
    guard !disposed else { return false }
    loading = false
    guard let (demuxer, plan) = opened else { return false }
    self.plan = plan
    durationNs = demuxer.durationNs
    pictureSize = NativeFormats.displaySize(plan.video)
    selectedAudio = (plan.audios.first { $0.track.isDefault } ?? plan.audios.first)?.track.number
    // Like libmpv: a forced subtitle shows, else one flagged default; none otherwise.
    selectedSubtitle = (plan.subtitles.first { $0.isForced } ?? plan.subtitles.first { $0.isDefault })?.number
    desiredRate = Self.clampRate(Float(request.rate))
    audioRenderer.volume = Float(min(max(request.volume, 0), 1))
    audioRenderer.isMuted = request.muted
    synchronizer.addRenderer(displayLayer)
    if selectedAudio != nil { synchronizer.addRenderer(audioRenderer) }
    let startNs = max(0, request.startMs ?? 0) * 1_000_000
    let audioFormat = plan.audios.first { $0.track.number == selectedAudio }?.format
    let subtitle = plan.subtitles.first { $0.number == selectedSubtitle }
    await onQueue {
      self.demuxer = demuxer
      self.qVideoTrack = plan.video.number
      self.qVideoFormat = plan.videoFormat
      self.qVideoFrameNs = plan.video.defaultDurationNs ?? 41_708_333
      self.qAudioTrack = self.selectedAudio
      self.qAudio = audioFormat
      self.qSubtitleTrack = subtitle?.number
      self.qSubtitleAss = subtitle.map(NativeFormats.isAss) ?? false
      self.qRunning = true
      self.restart(atNs: startNs)
      self.startPumping()
    }
    synchronizer.setRate(0, time: Self.time(ns: startNs))
    self.opened = true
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
    pendingVideo.removeAll()
    pendingAudio.removeAll()
    eof = false
    lastEndNs = ns
    lock.lock()
    sharedEndNs = nil
    cues.removeAll()
    lock.unlock()
    dropBeforeNs = ns
    needKeyframe = true
    demuxer?.seek(toNs: ns, videoTrack: qVideoTrack)
    pump()
  }

  private func pump() {
    guard qRunning, let demuxer else { return }
    drain()
    var reads = 0
    while !eof, reads < 600, pendingVideo.count < Self.maxPendingVideo, pendingAudio.count < Self.maxPendingAudio {
      let videoWants = !qVideoOff && displayLayer.isReadyForMoreMediaData
      let audioWants = qAudio != nil && audioRenderer.isReadyForMoreMediaData
      if !videoWants && !audioWants { break }
      guard let packet = demuxer.nextPacket() else {
        eof = true
        lock.lock()
        sharedEndNs = lastEndNs
        lock.unlock()
        break
      }
      reads += 1
      route(packet)
      drain()
    }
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

  private func route(_ p: MkvPacket) {
    if p.track == qVideoTrack {
      lastEndNs = max(lastEndNs, p.ptsNs + (p.durationNs ?? qVideoFrameNs))
      guard !qVideoOff, let format = qVideoFormat else { return }
      if needKeyframe {
        guard p.keyframe else { return }
        needKeyframe = false
      }
      if let sample = Self.videoSample(p, format: format, hidden: p.ptsNs < dropBeforeNs) {
        pendingVideo.append(sample)
      }
    } else if p.track == qAudioTrack, let audio = qAudio {
      let frameNs = Int64(Double(audio.framesPerPacket) / audio.sampleRate * 1_000_000_000)
      let end = p.ptsNs + frameNs
      lastEndNs = max(lastEndNs, end)
      guard end > dropBeforeNs else { return }
      if let sample = Self.audioSample(p, format: audio.description) { pendingAudio.append(sample) }
    } else if p.track == qSubtitleTrack {
      let text = NativeFormats.subtitleText(p.data, ass: qSubtitleAss)
      guard !text.isEmpty else { return }
      let end = p.ptsNs + (p.durationNs ?? 4_000_000_000)
      lock.lock()
      if !cues.contains(where: { $0.startNs == p.ptsNs && $0.text == text }) {
        cues.append(NativeCue(startNs: p.ptsNs, endNs: end, text: text))
        if cues.count > 400 { cues.removeFirst(cues.count - 400) }
      }
      lock.unlock()
    }
  }

  // MARK: - Sample buffers

  static func time(ns: Int64) -> CMTime { CMTime(value: ns, timescale: 1_000_000_000) }

  private static func blockBuffer(_ data: Data) -> CMBlockBuffer? {
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
      blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
      dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
    let ok = data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return false }
      return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0,
                                           dataLength: data.count) == noErr
    }
    return ok ? block : nil
  }

  static func videoSample(_ p: MkvPacket, format: CMVideoFormatDescription, hidden: Bool) -> CMSampleBuffer? {
    guard !p.data.isEmpty, let block = blockBuffer(p.data) else { return nil }
    var timing = CMSampleTimingInfo(
      duration: p.durationNs.map { time(ns: $0) } ?? .invalid,
      presentationTimeStamp: time(ns: p.ptsNs),
      decodeTimeStamp: .invalid)
    var size = p.data.count
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
      sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
      sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
    if !p.keyframe || hidden,
       let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
       CFArrayGetCount(attachments) > 0 {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      if !p.keyframe {
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
      }
      if hidden {
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
      }
    }
    return sample
  }

  private static func audioSample(_ p: MkvPacket, format: CMAudioFormatDescription) -> CMSampleBuffer? {
    guard !p.data.isEmpty, let block = blockBuffer(p.data) else { return nil }
    var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                              mDataByteSize: UInt32(p.data.count))
    var sample: CMSampleBuffer?
    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
      allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
      presentationTimeStamp: time(ns: p.ptsNs), packetDescriptions: &packet,
      sampleBufferOut: &sample) == noErr else { return nil }
    return sample
  }

  // MARK: - Playback

  private static func clampRate(_ rate: Float) -> Float {
    rate.isFinite && rate > 0 ? min(max(rate, 0.25), 4) : 1
  }

  private var currentNs: Int64 {
    let t = synchronizer.currentTime()
    guard t.isNumeric else { return 0 }
    let ns = Int64(t.seconds * 1_000_000_000)
    return max(0, durationNs > 0 ? min(ns, durationNs) : ns)
  }

  private var isPlaying: Bool { synchronizer.rate > 0 }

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
    synchronizer.rate = desiredRate
    setPumpInterval(playing: true)
    pip?.invalidatePlaybackState()
    onChange()
  }

  func pause() {
    wantsPlay = false
    synchronizer.rate = 0
    setPumpInterval(playing: false)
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
    let resume = isPlaying
    ended = false
    synchronizer.setRate(0, time: Self.time(ns: target))
    let ns = target
    await onQueue { self.restart(atNs: ns) }
    guard gen == seekGeneration, !disposed else { return }
    synchronizer.setRate(resume ? desiredRate : 0, time: Self.time(ns: target))
    updateSubtitle()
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
    gravity = value
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    displayLayer.videoGravity = value
    CATransaction.commit()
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
      queue.async {
        self.qAudioTrack = number
        self.qAudio = format
      }
    case "subtitle":
      if let trackId {
        guard trackId.hasPrefix("s"), let number = Int(trackId.dropFirst()),
              let track = plan.subtitles.first(where: { $0.number == number }) else { return }
        selectedSubtitle = number
        let ass = NativeFormats.isAss(track)
        queue.async {
          self.qSubtitleTrack = number
          self.qSubtitleAss = ass
        }
      } else {
        selectedSubtitle = nil
        queue.async { self.qSubtitleTrack = nil }
        surface?.nativeSubtitle = nil
      }
    default:
      return
    }
    // Read again from here so the new track's frames (or lines) around now arrive.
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
    for track in plan.subtitles {
      out.append(AvTrackMsg(id: "s\(track.number)", kind: "subtitle", selected: track.number == selectedSubtitle,
                            title: track.name, language: track.language))
    }
    return out
  }

  // MARK: - Tick (subtitles, the end, renderer errors, state pushes)

  private func startTick() {
    tick?.invalidate()
    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.onTick() }
    RunLoop.main.add(timer, forMode: .common)
    tick = timer
  }

  private func onTick() {
    guard opened, !disposed else { return }
    tickCount += 1
    updateSubtitle()
    if displayLayer.status == .failed || audioRenderer.status == .failed { recover() }
    if !ended, let end = endNs, currentNs >= end - 40_000_000 {
      ended = true
      wantsPlay = false
      synchronizer.rate = 0
      setPumpInterval(playing: false)
      pip?.invalidatePlaybackState()
      onChange()
      return
    }
    // A state every 250 ms while playing (Dart's clock).
    if isPlaying, tickCount % 3 == 0 { onChange() }
  }

  private var endNs: Int64? {
    lock.lock()
    defer { lock.unlock() }
    return sharedEndNs
  }

  /// A renderer that failed (the media engine was taken, e.g. in the background) reads again from
  /// where playback is; after three failures in a row the file goes to libmpv.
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

  private func updateSubtitle() {
    guard let surface else { return }
    guard selectedSubtitle != nil else {
      if surface.nativeSubtitle != nil { surface.nativeSubtitle = nil }
      return
    }
    let now = currentNs
    lock.lock()
    let lines = cues.filter { $0.startNs <= now && now < $0.endNs }.sorted { $0.startNs < $1.startNs }
    lock.unlock()
    let text = lines.isEmpty ? nil : lines.map(\.text).joined(separator: "\n")
    if surface.nativeSubtitle != text { surface.nativeSubtitle = text }
  }

  // MARK: - Surface and Picture in Picture

  func attach(_ view: AvPlayerLayerView, gravity value: AVLayerVideoGravity) {
    gravity = value
    displayLayer.videoGravity = value
    surface = view
    view.showNative(displayLayer)
    if !(pipActive || pipStarting) { makePip() }
    updateSubtitle()
    onChange()
  }

  func detach(_ view: AvPlayerLayerView) {
    guard surface === view else { return }
    // Picture in Picture keeps the layer while it shows.
    if !(pipActive || pipStarting) {
      view.hideNative(displayLayer)
      dropPip()
    }
    view.nativeSubtitle = nil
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
    guard opened, !(pipActive || pipStarting) else { return }
    if isPlaying, autoPip, pip?.isPictureInPicturePossible == true {
      var task = UIBackgroundTaskIdentifier.invalid
      task = UIApplication.shared.beginBackgroundTask(withName: "dovo.native.pip") {
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
        defer {
          if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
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

  /// The frame at the playhead as PNG: decoded with VideoToolbox from the keyframe before it with
  /// a second reader, so playback is never disturbed.
  @MainActor
  func snapshot() async -> Data? {
    guard opened, let url, let plan else { return nil }
    let target = currentNs
    let track = plan.video.number
    let format = plan.videoFormat
    return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: Self.decodeFrame(url: url, track: track, format: format, atNs: target))
      }
    }
  }

  private static func decodeFrame(url: URL, track: Int, format: CMVideoFormatDescription, atNs target: Int64) -> Data? {
    guard let reader = MkvDemuxer(url: url) else { return nil }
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
      guard let sample = videoSample(p, format: format, hidden: false) else { continue }
      VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
        status, _, image, pts, _ in
        guard status == noErr, let image else { return }
        let ns = Int64(pts.seconds * 1_000_000_000)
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

  // MARK: - State

  func makeState(playerId: Int64) -> AvStateMsg {
    let status: String
    if errorCode != nil {
      status = "failed"
    } else if loading || !opened {
      status = loading ? "loading" : "idle"
    } else if ended {
      status = "ended"
    } else if isPlaying {
      status = "playing"
    } else {
      status = startedOnce ? "paused" : "ready"
    }
    let positionMs = currentNs / 1_000_000
    return AvStateMsg(
      playerId: playerId,
      status: status,
      positionMs: positionMs,
      durationMs: durationNs / 1_000_000,
      // A local file: all of it is at hand.
      bufferedMs: durationNs / 1_000_000,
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
    synchronizer.rate = 0
    if pipActive || pipStarting { pip?.stopPictureInPicture() }
    dropPip()
    for token in appTokens { NotificationCenter.default.removeObserver(token) }
    appTokens = []
    if let surface {
      surface.hideNative(displayLayer)
      surface.nativeSubtitle = nil
    }
    surface = nil
    let layer = displayLayer
    let renderer = audioRenderer
    let sync = synchronizer
    queue.async {
      self.qRunning = false
      self.pumpTimer?.cancel()
      self.pumpTimer = nil
      self.demuxer = nil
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
    if playing { play() } else { pause() }
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    CMTimeRange(start: .zero, duration: Self.time(ns: max(durationNs, 1)))
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    !isPlaying
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

  func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                  completion completionHandler: @escaping () -> Void) {
    let target = currentNs / 1_000_000 + Int64(skipInterval.seconds * 1000)
    Task { @MainActor in
      await self.seek(positionMs: max(0, target), exact: false)
      completionHandler()
    }
  }
}
