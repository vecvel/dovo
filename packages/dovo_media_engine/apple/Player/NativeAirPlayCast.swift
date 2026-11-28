// OWNER: NAT-05
//
// AirPlay to a TV for files the native engine plays (docs/v1.2/player/NATIVE_ENGINE.md step 4).
// The native engine draws on a sample-buffer layer, which AirPlay can't send; so while an AirPlay
// route is on, the session's AVPlayer takes over with external playback, pointed at Dovo's own HLS
// stream of the same file (NativeHlsPackager behind NativeHlsServer on the Wi-Fi address).
//
// - Start: the stream is prepared while the native player keeps playing; once the AVPlayer item is
//   ready the native player pauses and holds (a "Playing on <TV>" card on its layer instead of the
//   last frame) and the AVPlayer resumes at the same moment with the same audio and subtitle.
// - Subtitles: SRT, teletext and plain SSA/ASS are WebVTT renditions the TV draws itself: the
//   video goes on untouched and selecting or deselecting one switches the rendition, no stream
//   swap. Picture subtitles (PGS, VobSub, DVB) and SSA/ASS that needs its styling play from a
//   second master playlist whose video has them burnt in, drawn by the phone's own renderers:
//   selecting one swaps the item to that stream at the same moment, selecting none swaps back.
//   Where a burn-in can't be made (no decoder for the re-encode, Dolby Vision profile 5), a text
//   subtitle falls back to its rendition.
// - Refinement: when the file turns out to change configuration where the playlists don't say so
//   (a scan finished late, or playback met it on a link), a packager made with the full picture
//   serves a new generation of the stream under "g<n>/" and the TV swaps to it at the same moment.
// - While cast: Dart sees the same track ids, duration and controls; position, status and the
//   AirPlay route come from the AVPlayer. Picture in Picture shows the card and drives the TV;
//   snapshots decode the TV's current frame from the file with a second reader; frame steps are
//   exact seeks on the TV.
// - End: when the route goes, the TV stops external playback, the stream fails, or the receiver
//   turns out to take sound only (a speaker), the native player picks up where the TV was. A
//   sound-only route is remembered for the session, so it isn't tried again.
//
// Main thread only, like the session. The server and packager exist only while a cast is on.
// Nothing is logged (rule 30).

import AVFoundation
import Foundation

public final class NativeAirPlayCast: NSObject {
  public enum End { case routeGone, audioOnly, failed, stopped }

  private let player: AVPlayer
  private let native: NativePlayer
  private let onChange: () -> Void
  private let onEnd: (End) -> Void

  private var packager: NativeHlsPackager?
  private var server: NativeHlsServer?
  /// The stream's source (a refined packager is made from it too).
  private var source: NativeHlsSource?
  /// Packagers by generation: 0 is the first; a refinement (a configuration change the first
  /// playlists didn't know) serves the next one under "g<n>/". Read on the server's queues.
  private let routeLock = NSLock()
  private var routes: [Int: NativeHlsPackager] = [:]
  private var generation = 0
  private var refining = false
  private var base: URL?
  private var item: AVPlayerItem?
  private var audibleGroup: AVMediaSelectionGroup?
  private var legibleGroup: AVMediaSelectionGroup?
  private var observations: [NSKeyValueObservation] = []
  private var tokens: [NSObjectProtocol] = []
  private var follow: Timer?
  private var audioNames: [Int: String] = [:]
  private var subtitleNames: [String: String] = [:]

  /// The AVPlayer has taken over from the native player.
  public private(set) var switched = false
  private var finished = false
  private var wantsPlay = false
  private var ended = false
  private var wasExternal = false
  private var applyingSelection = false
  private var selectedAudio: Int?
  /// The selected subtitle by its native id ("s<track>" embedded, "x<index>" file).
  private var selectedSubtitle: String?
  /// The picture subtitle burnt into the stream the TV plays, if any.
  private var burning: String?
  private var audioAtTakeOver: Int?
  private var subtitleAtTakeOver: String?
  /// Item loads in flight (a newer one supersedes an older).
  private var loadGeneration = 0
  /// Swapping to another master playlist: where the TV was, and whether the swap is under way.
  private var swapPositionMs: Int64?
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
  public static func shouldCast(_ native: NativePlayer) -> Bool {
    guard let route = airPlayRoute, let source = native.castSource else { return false }
    return !audioOnlyRoutes.contains(route.uid) && !refusedFiles.contains(source.url)
  }

  public init?(player: AVPlayer, native: NativePlayer, onChange: @escaping () -> Void, onEnd: @escaping (End) -> Void) {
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
  public func start() {
    let url = sourceURL
    let sidecars = native.castSidecars
    let burnTracks = native.castBurnTracks
    let subtitleIndex = native.castSubtitleIndex
    selectedAudio = native.selectedAudioTrack
    selectedSubtitle = native.selectedSubtitleId
    let audio = selectedAudio, subtitle = selectedSubtitle
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let source = NativeHlsSource.open(url, sidecars: sidecars, sidecarBurns: burnTracks,
                                        canvases: NativeSubtitles.castCanvases(mediaURL: url, index: subtitleIndex),
                                        subtitleIndex: subtitleIndex)
      let packager = source.map { NativeHlsPackager(source: $0, preferredAudio: audio, preferredSubtitle: subtitle) }
      let ready = packager?.prepare() ?? false
      // The subtitle selected now plays burnt in from the start when it needs to be and can be;
      // otherwise a text one is the TV's own rendition, on by default in the master playlist.
      let burn = ready ? subtitle.flatMap { id in
        packager?.needsBurnIn(id) == true && packager?.canBurn(id) == true ? id : nil
      } : nil
      DispatchQueue.main.async {
        guard let self, !self.finished, let packager, ready else {
          packager?.stop()
          self?.end(.failed)
          return
        }
        self.burning = burn
        self.source = source
        self.serve(packager)
      }
    }
  }

  private func serve(_ packager: NativeHlsPackager) {
    adopt(packager, generation: 0)
    let server = NativeHlsServer { [weak self] path in self?.route(path) }
    self.server = server
    server.start { [weak self] base in
      guard let self, !self.finished else { return }
      guard let base else { return self.end(.failed) }
      self.base = base
      self.load()
    }
  }

  /// Makes [packager] the one the TV plays from (generation [number] of the stream).
  private func adopt(_ packager: NativeHlsPackager, generation number: Int) {
    self.packager = packager
    generation = number
    audioNames = packager.audioNames
    subtitleNames = packager.subtitleNames
    packager.onRefine = { [weak self] result in DispatchQueue.main.async { self?.refine(result) } }
    routeLock.lock()
    routes[number] = packager
    routeLock.unlock()
  }

  /// A request of the TV: "g<n>/…" goes to generation n's packager, anything else to the first.
  private func route(_ path: String) -> NativeHlsPackager.Response? {
    var number = 0
    var rest = Substring(path)
    if path.hasPrefix("g"), let slash = path.firstIndex(of: "/"), let n = Int(path[path.index(after: path.startIndex)..<slash]) {
      number = n
      rest = path[path.index(after: slash)...]
    }
    routeLock.lock()
    let target = routes[number]
    routeLock.unlock()
    return target?.respond(String(rest))
  }

  /// The file changes configuration where the TV's playlists don't say so (the scan found it, or
  /// playback met it): a packager made with the full picture is prepared off the main thread, then
  /// the TV swaps to its stream at the same moment, with the same audio and subtitle. Until then
  /// the old stream holds back the segments it would show wrong.
  private func refine(_ result: NativeHlsScanResult) {
    guard !finished, !refining, let source else { return }
    refining = true
    let audio = selectedAudio, subtitle = selectedSubtitle, burnt = burning
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let next = NativeHlsPackager(source: source, preferredAudio: audio, preferredSubtitle: subtitle, known: result)
      let ready = next.prepare()
      let burns = ready && burnt.map { next.canBurn($0) } == true
      DispatchQueue.main.async {
        guard let self, !self.finished, ready else {
          next.stop()
          self?.refining = false
          return
        }
        let old = self.packager
        self.adopt(next, generation: self.generation + 1)
        if burnt != nil, !burns { self.burning = nil }
        self.refining = false
        self.load()
        // The old stream stays a while for requests in flight, then goes.
        let retired = self.generation - 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
          guard let self else { return }
          self.routeLock.lock()
          self.routes[retired] = nil
          self.routeLock.unlock()
          DispatchQueue.global(qos: .utility).async { old?.stop() }
        }
      }
    }
  }

  /// The master playlist of the stream the TV should play: with the burnt-in subtitle, if any.
  private var masterURL: URL? {
    guard let base else { return nil }
    let root = generation > 0 ? base.appendingPathComponent("g\(generation)") : base
    if let burning { return root.appendingPathComponent("master-p\(burning).m3u8") }
    return root.appendingPathComponent("master.m3u8")
  }

  /// Loads the current master playlist; once playable it becomes the AVPlayer's item (the first
  /// one, or a swap at the TV's current moment).
  private func load() {
    guard let url = masterURL else { return end(.failed) }
    loadGeneration += 1
    let generation = loadGeneration
    let asset = AVURLAsset(url: url)
    asset.loadValuesAsynchronously(forKeys: ["playable", "availableMediaCharacteristicsWithMediaSelectionOptions"]) { [weak self] in
      DispatchQueue.main.async {
        guard let self, !self.finished, generation == self.loadGeneration else { return }
        var error: NSError?
        guard asset.statusOfValue(forKey: "playable", error: &error) == .loaded, asset.isPlayable else { return self.end(.failed) }
        self.audibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
        self.legibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain
        if self.switched {
          // The TV goes on from where it is in the other stream.
          self.swapPositionMs = nativeMs(self.player.currentTime())
          self.player.pause()
        }
        self.item = item
        self.observe(item)
        self.player.replaceCurrentItem(with: item)
      }
    }
  }

  private func observe(_ item: AVPlayerItem) {
    unobserve()
    observations = [
      item.observe(\.status, options: [.new]) { [weak self] item, _ in
        nativeOnMain { self?.statusChanged(item) }
      },
      player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
        nativeOnMain { self?.externalChanged(player.isExternalPlaybackActive) }
      },
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
        nativeOnMain {
          self?.followTV()
          self?.onChange()
        }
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
      center.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self, weak item] _ in
        guard let self, let item else { return }
        self.selectionChanged(item)
      },
    ]
  }

  private func unobserve() {
    for o in observations { o.invalidate() }
    observations = []
    for t in tokens { NotificationCenter.default.removeObserver(t) }
    tokens = []
  }

  private func statusChanged(_ item: AVPlayerItem) {
    guard item === self.item, !finished else { return }
    switch item.status {
    case .readyToPlay where !switched: takeOver(item)
    case .readyToPlay where swapPositionMs != nil: finishSwap(item)
    case .failed: end(.failed)
    default: onChange()
    }
  }

  /// The item is ready: the native player pauses and holds, and the TV goes on from the same
  /// moment.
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
    selectedSubtitle = native.selectedSubtitleId
    audioAtTakeOver = selectedAudio
    subtitleAtTakeOver = selectedSubtitle
    native.holdForCast(self, routeName: Self.airPlayRoute?.portName)
    startFollowing()
    applySelection(item)
    player.seek(to: CMTime(value: positionMs, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
      nativeOnMain {
        guard let self, !self.finished else { return }
        if self.wantsPlay { self.startRate() }
        self.followTV()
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

  /// The swapped-in item is ready: on from where the TV was, playing if it played.
  private func finishSwap(_ item: AVPlayerItem) {
    let positionMs = swapPositionMs ?? 0
    applySelection(item)
    player.seek(to: CMTime(value: positionMs, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
      nativeOnMain {
        guard let self, !self.finished, item === self.item else { return }
        self.swapPositionMs = nil
        if self.wantsPlay && !self.ended { self.startRate() }
        self.followTV()
        self.onChange()
        // The route should still carry the picture; if it doesn't within a moment, hand back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
          guard let self, !self.finished, self.swapPositionMs == nil, !self.player.isExternalPlaybackActive else { return }
          self.end(.routeGone)
        }
      }
    }
    onChange()
  }

  private func applySelection(_ item: AVPlayerItem) {
    applyingSelection = true
    defer { applyingSelection = false }
    if let group = audibleGroup, let number = selectedAudio, let name = audioNames[number],
       let option = group.options.first(where: { $0.displayName == name }) {
      item.select(option, in: group)
    }
    if let group = legibleGroup {
      // A burnt-in subtitle is in the picture: no text subtitle over it.
      if burning == nil, let id = selectedSubtitle, let name = subtitleNames[id],
         let option = group.options.first(where: { $0.displayName == name }) {
        item.select(option, in: group)
      } else if group.allowsEmptySelection {
        item.select(nil, in: group)
      }
    }
  }

  /// Reflects audio/text-subtitle changes made on the AirPlay receiver back into Dovo's state.
  private func selectionChanged(_ item: AVPlayerItem) {
    guard item === self.item, !finished, switched, swapPositionMs == nil, !applyingSelection else { return }
    audibleGroup = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
    legibleGroup = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    let selection = item.currentMediaSelection
    var changed = false
    if let group = audibleGroup, let chosen = selection.selectedMediaOption(in: group),
       let number = Self.matchName(chosen, in: audioNames), number != selectedAudio {
      selectedAudio = number
      changed = true
    }
    if burning == nil, let group = legibleGroup {
      let next = selection.selectedMediaOption(in: group).flatMap { Self.matchName($0, in: subtitleNames) }
      if next != selectedSubtitle {
        selectedSubtitle = next
        changed = true
      }
    }
    if changed { onChange() }
  }

  private static func matchName<K>(_ option: AVMediaSelectionOption, in names: [K: String]) -> K? {
    if let key = names.first(where: { $0.value == option.displayName })?.key { return key }
    let title = AVMetadataItem.metadataItems(from: option.commonMetadata, filteredByIdentifier: .commonIdentifierTitle)
      .first?.stringValue
    if let title, let key = names.first(where: { $0.value == title })?.key { return key }
    return nil
  }

  private func externalChanged(_ active: Bool) {
    if active {
      wasExternal = true
    } else if wasExternal && switched && swapPositionMs == nil {
      // (A swap replaces the item, which may drop external playback for a moment.)
      end(.routeGone)
    }
    onChange()
  }

  /// The audio route changed: a cast whose AirPlay route is gone ends.
  public func routeChanged() {
    guard !finished else { return }
    if Self.airPlayRoute == nil { end(.routeGone) }
  }

  // MARK: - Following the TV

  /// The held native player's clock follows the TV (Picture in Picture's progress, snapshots).
  private func startFollowing() {
    follow?.invalidate()
    let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.followTV() }
    RunLoop.main.add(timer, forMode: .common)
    follow = timer
  }

  private func followTV() {
    guard switched, !finished, swapPositionMs == nil else { return }
    native.followCast(positionNs: nativeMs(player.currentTime()) * 1_000_000,
                      rate: player.timeControlStatus == .playing ? player.rate : 0)
  }

  // MARK: - Ending

  /// Ends the cast; the native player continues from where the TV was.
  public func end(_ reason: End) {
    guard !finished else { return }
    let positionMs = switched ? (swapPositionMs ?? nativeMs(player.currentTime())) : nil
    let resume = wantsPlay && !ended
    let wasSwitched = switched
    teardown()
    switch reason {
    case .audioOnly: if let routeId { Self.audioOnlyRoutes.insert(routeId) }
    case .failed: Self.refusedFiles.insert(sourceURL)
    default: break
    }
    if wasSwitched {
      native.releaseFromCast()
      // Tracks changed on the TV carry over.
      if let audio = selectedAudio, audio != audioAtTakeOver {
        native.selectTrack(kind: "audio", trackId: "a\(audio)")
      }
      if selectedSubtitle != subtitleAtTakeOver {
        native.selectTrack(kind: "subtitle", trackId: selectedSubtitle)
      }
      let native = self.native
      let target = positionMs ?? native.positionMs
      Task { @MainActor in
        await native.seek(positionMs: target, exact: true)
        if resume { native.play() }
      }
    }
    onEnd(reason)
  }

  /// Drops the cast without handing back (the session is closing the file).
  public func cancel() {
    guard !finished else { return }
    teardown()
    native.releaseFromCast()
  }

  private func teardown() {
    finished = true
    unobserve()
    follow?.invalidate()
    follow = nil
    if item != nil, player.currentItem === item {
      player.pause()
      player.replaceCurrentItem(with: nil)
    }
    item = nil
    server?.stop()
    server = nil
    routeLock.lock()
    let all = Array(routes.values)
    routes.removeAll()
    routeLock.unlock()
    self.packager = nil
    DispatchQueue.global(qos: .utility).async { for p in all { p.stop() } }
  }

  // MARK: - Transport (before the take-over, the native player still plays)

  private var desiredRate: Float = 1

  private func startRate() {
    NativeAudioSessionGate.activate()
    if #available(iOS 16.0, *) { player.defaultRate = desiredRate }
    player.rate = desiredRate
  }

  public func play() {
    guard switched else { return native.play() }
    wantsPlay = true
    guard swapPositionMs == nil else { return onChange() } // the swap starts it
    if ended {
      ended = false
      player.seek(to: .zero) { [weak self] _ in nativeOnMain { if self?.wantsPlay == true { self?.startRate() } } }
      return
    }
    startRate()
    onChange()
  }

  public func pause() {
    guard switched else { return native.pause() }
    wantsPlay = false
    player.pause()
    followTV()
    onChange()
  }

  @MainActor
  public func seek(positionMs: Int64, exact: Bool) async {
    guard switched else { return await native.seek(positionMs: positionMs, exact: exact) }
    ended = false
    if swapPositionMs != nil {
      // Mid-swap: the new item starts there instead.
      swapPositionMs = max(0, positionMs)
      return onChange()
    }
    let tolerance: CMTime = exact ? .zero : .positiveInfinity
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      player.seek(to: CMTime(value: max(0, positionMs), timescale: 1000), toleranceBefore: tolerance,
                  toleranceAfter: tolerance) { _ in DispatchQueue.main.async { continuation.resume() } }
    }
    followTV()
    onChange()
  }

  /// Steps [count] frames on the TV: paused, then an exact seek by that many frame lengths
  /// (receivers don't step an AirPlay stream themselves).
  public func stepFrames(_ count: Int64) {
    guard switched else { return native.stepFrames(count) }
    guard count != 0 else { return }
    pause()
    let frameNs = native.frameDurationNs
    let nowNs = nativeMs(player.currentTime()) * 1_000_000
    let targetMs = max(0, nowNs + Int64(max(min(count, 1000), -1000)) * frameNs) / 1_000_000
    Task { @MainActor in await self.seek(positionMs: targetMs, exact: true) }
  }

  /// The TV's current frame as PNG, decoded from the file with a second reader.
  @MainActor
  public func snapshot() async -> Data? {
    guard switched else { return await native.snapshot() }
    let positionMs = swapPositionMs ?? nativeMs(player.currentTime())
    return await native.snapshot(atNs: positionMs * 1_000_000)
  }

  public func setRate(_ rate: Double) {
    native.setRate(rate)
    desiredRate = rate.isFinite && rate > 0 ? Float(min(max(rate, 0.25), 2)) : 1
    if switched, player.rate != 0 { player.rate = desiredRate }
    onChange()
  }

  public func setVolume(_ volume: Double) {
    native.setVolume(volume)
    player.volume = Float(min(max(volume, 0), 1))
    onChange()
  }

  public func setMuted(_ muted: Bool) {
    native.setMuted(muted)
    player.isMuted = muted
    onChange()
  }

  /// Audio switches on the TV; a subtitle swaps to the stream with it burnt in (and back when none
  /// is chosen).
  public func selectTrack(kind: String, trackId: String?) {
    guard switched, let item else { return native.selectTrack(kind: kind, trackId: trackId) }
    switch kind {
    case "audio":
      guard let trackId, trackId.hasPrefix("a"), let number = Int(trackId.dropFirst()), audioNames[number] != nil else { return }
      selectedAudio = number
    case "subtitle":
      if let trackId {
        guard subtitleNames[trackId] != nil else { return }
        return burn(trackId)
      }
      selectedSubtitle = nil
      if burning != nil {
        burning = nil
        load()
        return onChange()
      }
    default:
      return
    }
    applySelection(item)
    onChange()
  }

  /// Shows subtitle [id] on the TV. A text subtitle the TV can draw itself (SRT, teletext, plain
  /// SSA/ASS) is selected as its WebVTT rendition: the video goes on untouched, no stream swap. A
  /// picture subtitle, or SSA/ASS that needs its styling, swaps to the stream with it burnt in
  /// (the variant is made off the main thread first); one that can't be made falls back to the
  /// rendition when it is text, else leaves the subtitle as it was.
  private func burn(_ id: String) {
    guard id != burning, let packager else {
      selectedSubtitle = id
      return onChange()
    }
    let previous = selectedSubtitle
    selectedSubtitle = id
    onChange()
    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak packager] in
      let needs = packager?.needsBurnIn(id) ?? true
      let ok = needs && packager?.canBurn(id) == true
      let text = packager?.isTextRendition(id) ?? false
      DispatchQueue.main.async {
        guard let self, !self.finished, self.selectedSubtitle == id else { return }
        guard ok else {
          guard text else {
            self.selectedSubtitle = previous
            return self.onChange()
          }
          if self.burning != nil {
            self.burning = nil
            self.load()
          } else if let item = self.item {
            self.applySelection(item)
          }
          return self.onChange()
        }
        self.burning = id
        self.load()
        self.onChange()
      }
    }
  }

  // MARK: - State

  /// The state Dart sees: the native player's until the take-over, then the TV's position and
  /// status with the native track list (same ids), the AirPlay route and the held player's
  /// Picture in Picture.
  public func makeState(playerId: Int64) -> NativePlayerState {
    let base = native.makeState(playerId: playerId)
    guard switched, let item else { return base }
    let status: String
    if swapPositionMs != nil || item.status != .readyToPlay {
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
    let now = swapPositionMs.map { CMTime(value: $0, timescale: 1000) } ?? item.currentTime()
    var buffered: Int64 = 0
    for value in item.loadedTimeRanges where value.timeRangeValue.end >= now {
      buffered = nativeMs(value.timeRangeValue.end)
      break
    }
    let tracks = base.tracks.map { t -> NativePlayerTrack in
      switch t.kind {
      case "audio": return NativePlayerTrack(id: t.id, kind: t.kind, selected: t.id == "a\(selectedAudio ?? -1)", title: t.title, language: t.language)
      case "subtitle": return NativePlayerTrack(id: t.id, kind: t.kind, selected: t.id == selectedSubtitle, title: t.title, language: t.language)
      default: return t
      }
    }
    return NativePlayerState(
      playerId: playerId,
      status: status,
      positionMs: min(nativeMs(now), base.durationMs > 0 ? base.durationMs : .max),
      durationMs: base.durationMs,
      bufferedMs: min(buffered, base.durationMs),
      rate: Double(desiredRate),
      volume: Double(player.volume),
      muted: player.isMuted,
      width: base.width,
      height: base.height,
      isLive: false,
      pipPossible: base.pipPossible,
      pipActive: base.pipActive,
      // From the take-over on the picture is the TV's (a sound-only receiver hands back).
      externalPlaybackActive: true,
      externalRouteName: Self.airPlayRoute?.portName,
      tracks: tracks,
      errorCode: nil,
      errorMessage: nil
    )
  }
}

// MARK: - Picture in Picture while cast

extension NativeAirPlayCast: NativeCastRemote {
  var isPlayingOnTV: Bool { wantsPlay && !ended }

  func skip(byMs ms: Int64, completion: @escaping () -> Void) {
    let nowMs = swapPositionMs ?? nativeMs(player.currentTime())
    Task { @MainActor in
      await self.seek(positionMs: max(0, nowMs + ms), exact: false)
      completion()
    }
  }
}
