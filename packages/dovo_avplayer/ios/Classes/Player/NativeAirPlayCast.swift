// OWNER: NAT-05
//
// AirPlay to a TV for files the native engine plays (docs/v1.2/player/NATIVE_ENGINE.md step 4).
// The native engine draws on a sample-buffer layer, which AirPlay can't send; so while an AirPlay
// route is on, the session's AVPlayer takes over with external playback, pointed at Dovo's own HLS
// stream of the same file (NativeHlsPackager behind NativeHlsServer on the Wi-Fi address).
//
// - Start: the stream is prepared while the native player keeps playing; once the AVPlayer item is
//   ready the native player pauses and the AVPlayer resumes at the same moment with the same audio
//   and subtitle track (text subtitles go to the TV as WebVTT; picture subtitles can't).
// - While cast: Dart sees the same track ids, duration and controls; position, status and the
//   AirPlay route come from the AVPlayer.
// - End: when the route goes, the TV stops external playback, the stream fails, or the receiver
//   turns out to take sound only (a speaker), the native player picks up where the TV was. A
//   sound-only route is remembered for the session, so it isn't tried again.
//
// Main thread only, like the session. The server and packager exist only while a cast is on.
// Nothing is logged (rule 30).

import AVFoundation
import Foundation

final class NativeAirPlayCast: NSObject {
  enum End { case routeGone, audioOnly, failed, stopped }

  private let player: AVPlayer
  private let native: NativeMkvPlayer
  private let onChange: () -> Void
  private let onEnd: (End) -> Void

  private var packager: NativeHlsPackager?
  private var server: NativeHlsServer?
  private var item: AVPlayerItem?
  private var audibleGroup: AVMediaSelectionGroup?
  private var legibleGroup: AVMediaSelectionGroup?
  private var observations: [NSKeyValueObservation] = []
  private var tokens: [NSObjectProtocol] = []
  private var audioNames: [Int: String] = [:]
  private var subtitleNames: [Int: String] = [:]

  /// The AVPlayer has taken over from the native player.
  private(set) var switched = false
  private var finished = false
  private var wantsPlay = false
  private var ended = false
  private var wasExternal = false
  private var selectedAudio: Int?
  private var selectedSubtitle: Int?
  private var audioAtTakeOver: Int?
  private var subtitleAtTakeOver: Int?
  private let routeId: String?
  private let sourceURL: URL

  /// Receivers that took only sound, and files the TV refused, this session (not tried again).
  private static var audioOnlyRoutes: Set<String> = []
  private static var refusedFiles: Set<URL> = []

  /// The active AirPlay output, if any.
  static var airPlayRoute: AVAudioSessionPortDescription? {
    AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
  }

  /// Whether [native] should go to the TV of the current AirPlay route.
  static func shouldCast(_ native: NativeMkvPlayer) -> Bool {
    guard let route = airPlayRoute, let source = native.castSource else { return false }
    return !audioOnlyRoutes.contains(route.uid) && !refusedFiles.contains(source.url)
  }

  init?(player: AVPlayer, native: NativeMkvPlayer, onChange: @escaping () -> Void, onEnd: @escaping (End) -> Void) {
    guard let source = native.castSource else { return nil }
    self.player = player
    self.native = native
    self.onChange = onChange
    self.onEnd = onEnd
    routeId = Self.airPlayRoute?.uid
    sourceURL = source.url
    super.init()
  }

  // MARK: - Starting

  /// Prepares the stream off the main thread, then serves it and loads it into the AVPlayer.
  func start() {
    let url = sourceURL
    selectedAudio = native.selectedAudioTrack
    selectedSubtitle = Self.textSubtitle(native.selectedSubtitleId)
    let audio = selectedAudio, subtitle = selectedSubtitle
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let packager = NativeHlsSource.matroska(url).map { NativeHlsPackager(source: $0, preferredAudio: audio, preferredSubtitle: subtitle) }
      let ready = packager?.prepare() ?? false
      DispatchQueue.main.async {
        guard let self, !self.finished, let packager, ready else {
          packager?.stop()
          self?.end(.failed)
          return
        }
        self.serve(packager)
      }
    }
  }

  private func serve(_ packager: NativeHlsPackager) {
    self.packager = packager
    audioNames = packager.audioNames
    subtitleNames = packager.subtitleNames
    let server = NativeHlsServer { [weak packager] path in packager?.respond(path) }
    self.server = server
    server.start { [weak self] base in
      guard let self, !self.finished else { return }
      guard let base else { return self.end(.failed) }
      self.load(base.appendingPathComponent("master.m3u8"))
    }
  }

  private func load(_ url: URL) {
    let asset = AVURLAsset(url: url)
    asset.loadValuesAsynchronously(forKeys: ["playable", "availableMediaCharacteristicsWithMediaSelectionOptions"]) { [weak self] in
      DispatchQueue.main.async {
        guard let self, !self.finished else { return }
        var error: NSError?
        guard asset.statusOfValue(forKey: "playable", error: &error) == .loaded, asset.isPlayable else { return self.end(.failed) }
        self.audibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
        self.legibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain
        self.item = item
        self.observe(item)
        self.player.replaceCurrentItem(with: item)
      }
    }
  }

  private func observe(_ item: AVPlayerItem) {
    observations = [
      item.observe(\.status, options: [.new]) { [weak self] item, _ in
        avOnMain { self?.statusChanged(item) }
      },
      player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
        avOnMain { self?.externalChanged(player.isExternalPlaybackActive) }
      },
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
        avOnMain { self?.onChange() }
      },
    ]
    let center = NotificationCenter.default
    tokens = [
      center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
        self?.ended = true
        self?.wantsPlay = false
        self?.onChange()
      },
      center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
        self?.end(.failed)
      },
    ]
  }

  private func statusChanged(_ item: AVPlayerItem) {
    guard item === self.item, !finished else { return }
    switch item.status {
    case .readyToPlay where !switched: takeOver(item)
    case .failed: end(.failed)
    default: onChange()
    }
  }

  /// The item is ready: the native player pauses and the TV goes on from the same moment.
  private func takeOver(_ item: AVPlayerItem) {
    switched = true
    wantsPlay = native.wantsPlayback
    let positionMs = native.positionMs
    let state = native.makeState(playerId: 0)
    native.pause()
    player.volume = Float(state.volume)
    player.isMuted = state.muted
    desiredRate = Float(min(max(state.rate, 0.25), 2))
    selectedAudio = native.selectedAudioTrack
    selectedSubtitle = Self.textSubtitle(native.selectedSubtitleId)
    audioAtTakeOver = selectedAudio
    subtitleAtTakeOver = selectedSubtitle
    applySelection(item)
    player.seek(to: CMTime(value: positionMs, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
      avOnMain {
        guard let self, !self.finished else { return }
        if self.wantsPlay { self.startRate() }
        self.onChange()
      }
    }
    // A receiver that takes only sound never starts external playback: back to the native engine.
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
      guard let self, !self.finished, self.switched, !self.player.isExternalPlaybackActive else { return }
      self.end(.audioOnly)
    }
    onChange()
  }

  private func applySelection(_ item: AVPlayerItem) {
    if let group = audibleGroup, let number = selectedAudio, let name = audioNames[number],
       let option = group.options.first(where: { $0.displayName == name }) {
      item.select(option, in: group)
    }
    if let group = legibleGroup {
      if let number = selectedSubtitle, let name = subtitleNames[number],
         let option = group.options.first(where: { $0.displayName == name }) {
        item.select(option, in: group)
      } else if group.allowsEmptySelection {
        item.select(nil, in: group)
      }
    }
  }

  private func externalChanged(_ active: Bool) {
    if active {
      wasExternal = true
    } else if wasExternal && switched {
      end(.routeGone)
    }
    onChange()
  }

  /// The audio route changed: a cast whose AirPlay route is gone ends.
  func routeChanged() {
    guard !finished else { return }
    if Self.airPlayRoute == nil { end(.routeGone) }
  }

  // MARK: - Ending

  /// Ends the cast; the native player continues from where the TV was.
  func end(_ reason: End) {
    guard !finished else { return }
    let positionMs = switched ? AvPlayerSession.ms(player.currentTime()) : nil
    let resume = wantsPlay && !ended
    let wasSwitched = switched
    teardown()
    switch reason {
    case .audioOnly: if let routeId { Self.audioOnlyRoutes.insert(routeId) }
    case .failed: Self.refusedFiles.insert(sourceURL)
    default: break
    }
    if wasSwitched {
      // Tracks changed on the TV carry over.
      if let audio = selectedAudio, audio != audioAtTakeOver {
        native.selectTrack(kind: "audio", trackId: "a\(audio)")
      }
      if selectedSubtitle != subtitleAtTakeOver {
        native.selectTrack(kind: "subtitle", trackId: selectedSubtitle.map { "s\($0)" })
      }
      if let positionMs {
        let native = self.native
        Task { @MainActor in
          await native.seek(positionMs: positionMs, exact: true)
          if resume { native.play() }
        }
      }
    }
    onEnd(reason)
  }

  /// Drops the cast without handing back (the session is closing the file).
  func cancel() {
    guard !finished else { return }
    teardown()
  }

  private func teardown() {
    finished = true
    for o in observations { o.invalidate() }
    observations = []
    for t in tokens { NotificationCenter.default.removeObserver(t) }
    tokens = []
    if item != nil, player.currentItem === item {
      player.pause()
      player.replaceCurrentItem(with: nil)
    }
    item = nil
    server?.stop()
    server = nil
    let packager = self.packager
    self.packager = nil
    DispatchQueue.global(qos: .utility).async { packager?.stop() }
  }

  // MARK: - Transport (before the take-over, the native player still plays)

  private var desiredRate: Float = 1

  private func startRate() {
    AvAudioSessionGate.activate()
    if #available(iOS 16.0, *) { player.defaultRate = desiredRate }
    player.rate = desiredRate
  }

  func play() {
    guard switched else { return native.play() }
    wantsPlay = true
    if ended {
      ended = false
      player.seek(to: .zero) { [weak self] _ in avOnMain { if self?.wantsPlay == true { self?.startRate() } } }
      return
    }
    startRate()
    onChange()
  }

  func pause() {
    guard switched else { return native.pause() }
    wantsPlay = false
    player.pause()
    onChange()
  }

  @MainActor
  func seek(positionMs: Int64, exact: Bool) async {
    guard switched else { return await native.seek(positionMs: positionMs, exact: exact) }
    ended = false
    let tolerance: CMTime = exact ? .zero : .positiveInfinity
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      player.seek(to: CMTime(value: max(0, positionMs), timescale: 1000), toleranceBefore: tolerance,
                  toleranceAfter: tolerance) { _ in DispatchQueue.main.async { continuation.resume() } }
    }
    onChange()
  }

  func setRate(_ rate: Double) {
    native.setRate(rate)
    desiredRate = rate.isFinite && rate > 0 ? Float(min(max(rate, 0.25), 2)) : 1
    if switched, player.rate != 0 { player.rate = desiredRate }
    onChange()
  }

  func setVolume(_ volume: Double) {
    native.setVolume(volume)
    player.volume = Float(min(max(volume, 0), 1))
    onChange()
  }

  func setMuted(_ muted: Bool) {
    native.setMuted(muted)
    player.isMuted = muted
    onChange()
  }

  /// Audio and text subtitle tracks switch on the TV; picture subtitles can't go there.
  func selectTrack(kind: String, trackId: String?) {
    guard switched, let item else { return native.selectTrack(kind: kind, trackId: trackId) }
    switch kind {
    case "audio":
      guard let trackId, trackId.hasPrefix("a"), let number = Int(trackId.dropFirst()), audioNames[number] != nil else { return }
      selectedAudio = number
    case "subtitle":
      if let trackId {
        guard let number = Self.textSubtitle(trackId), subtitleNames[number] != nil else { return }
        selectedSubtitle = number
      } else {
        selectedSubtitle = nil
      }
    default:
      return
    }
    applySelection(item)
    onChange()
  }

  /// The track number of a native subtitle id when it is an embedded track ("s<number>").
  private static func textSubtitle(_ id: String?) -> Int? {
    guard let id, id.hasPrefix("s") else { return nil }
    return Int(id.dropFirst())
  }

  // MARK: - State

  /// The state Dart sees: the native player's until the take-over, then the TV's position and
  /// status with the native track list (same ids) and the AirPlay route.
  func makeState(playerId: Int64) -> AvStateMsg {
    let base = native.makeState(playerId: playerId)
    guard switched, let item else { return base }
    let status: String
    if item.status != .readyToPlay {
      status = "buffering"
    } else if ended {
      status = "ended"
    } else {
      switch player.timeControlStatus {
      case .playing: status = "playing"
      case .waitingToPlayAtSpecifiedRate: status = "buffering"
      default: status = "paused"
      }
    }
    let now = item.currentTime()
    var buffered: Int64 = 0
    for value in item.loadedTimeRanges where value.timeRangeValue.end >= now {
      buffered = AvPlayerSession.ms(value.timeRangeValue.end)
      break
    }
    let external = player.isExternalPlaybackActive
    let subtitleId = selectedSubtitle.map { "s\($0)" }
    let tracks = base.tracks.map { t -> AvTrackMsg in
      switch t.kind {
      case "audio": return AvTrackMsg(id: t.id, kind: t.kind, selected: t.id == "a\(selectedAudio ?? -1)", title: t.title, language: t.language)
      case "subtitle": return AvTrackMsg(id: t.id, kind: t.kind, selected: t.id == subtitleId, title: t.title, language: t.language)
      default: return t
      }
    }
    return AvStateMsg(
      playerId: playerId,
      status: status,
      positionMs: min(AvPlayerSession.ms(now), base.durationMs > 0 ? base.durationMs : .max),
      durationMs: base.durationMs,
      bufferedMs: min(buffered, base.durationMs),
      rate: Double(desiredRate),
      volume: Double(player.volume),
      muted: player.isMuted,
      width: base.width,
      height: base.height,
      isLive: false,
      pipPossible: false,
      pipActive: false,
      externalPlaybackActive: external,
      externalRouteName: external ? Self.airPlayRoute?.portName : nil,
      tracks: tracks,
      errorCode: nil,
      errorMessage: nil
    )
  }
}
