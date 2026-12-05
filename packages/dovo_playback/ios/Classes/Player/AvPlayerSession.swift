// OWNER: HYB-01
//
// One native player (docs/v1.2/player/HYBRID_PLAYER.md, HYB-01): an AVPlayer, the item it plays,
// the surface layer it draws into and the Picture in Picture controller of that layer. Everything
// runs on the main thread: Pigeon calls arrive there, KVO and notification callbacks hop there, and
// the async calls are @MainActor.
//
// The whole state goes to Dart as one AvStateMsg after every change (coalesced to one message per
// main-queue turn) and every 250 ms while playing; the periodic observer exists only while
// playing, so a paused or stopped player costs no wake-ups. Playback stays on AVFoundation's
// hardware path: the surface is an AVPlayerLayer composed by iOS, and the snapshot video output is
// attached only for the moment a snapshot is taken.
//
// Nothing is logged here, least of all a URL, a path, a title or a track name (rule 30).

import AVFoundation
import AVKit
import CoreImage
import UIKit
import DovoMediaEngine

/// Where a session's states go (the plugin forwards them to AvPlayerFlutterApi).
protocol AvStateSink: AnyObject {
  func send(_ state: AvStateMsg)
  func restorePip(playerId: Int64, onFailure: @escaping () -> Void)
}

/// Host view for the session's persistent AVPlayerLayer or NativePlayer's display layer, and the
/// subtitles of either (AVPlayer's captions drawn by AvCaptionRenderer, the native engine's images).
final class AvPlayerLayerView: UIView, NativeVideoSurface {
  /// The session's persistent AVPlayerLayer while attached to this host view.
  private var avLayer: AVPlayerLayer?

  /// Called when the view enters or leaves a window (Flutter adds a platform view to its window
  /// only once a frame composites it, after the view was created).
  var onWindowChange: (() -> Void)?

  override func didMoveToWindow() {
    super.didMoveToWindow()
    // The subtitles' lift above the controls is measured in the window.
    setNeedsLayout()
    onWindowChange?()
  }

  func showAvLayer(_ layer: AVPlayerLayer) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if avLayer !== layer {
      avLayer?.removeFromSuperlayer()
      avLayer = layer
      layer.frame = bounds
      self.layer.insertSublayer(layer, at: 0)
    } else if layer.superlayer !== self.layer {
      layer.frame = bounds
      self.layer.insertSublayer(layer, at: 0)
    }
    // AVPlayer's captions, above its picture.
    if subtitleLayer.superlayer !== self.layer { self.layer.addSublayer(subtitleLayer) }
    CATransaction.commit()
    setNeedsLayout()
  }

  func hideAvLayer(_ layer: AVPlayerLayer) {
    guard avLayer === layer else { return }
    layer.removeFromSuperlayer()
    avLayer = nil
    setCaptions([])
  }

  // MARK: AVPlayer's captions

  /// The caption cues showing now (AVPlayerItemLegibleOutput's strings), kept to draw them again
  /// at a new size.
  private var captions: [NSAttributedString] = []
  private var captionPixels: CGSize = .zero

  /// Shows [cues] over AVPlayer's picture (none: clears them).
  func setCaptions(_ cues: [NSAttributedString]) {
    guard !(cues.isEmpty && captions.isEmpty) else { return }
    captions = cues
    drawCaptions()
  }

  private func drawCaptions() {
    captionPixels = nativeSubtitlePixelSize
    setNativeSubtitle(AvCaptionRenderer.image(captions, pixels: captionPixels), force: true)
  }

  // MARK: Native engine (docs/v1.2/player/NATIVE_ENGINE.md)

  /// The native engine's display layer, above the (then idle) AVPlayerLayer, and its subtitles.
  private var nativeLayer: CALayer?
  private let subtitleLayer: CALayer = {
    let layer = CALayer()
    layer.contentsGravity = .resize
    layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    return layer
  }()

  /// The video picture's size (for where the picture, and so the subtitles, sit).
  var nativePictureSize: CGSize = .zero {
    didSet { if nativePictureSize != oldValue { setNeedsLayout() } }
  }

  var nativeGravity: AVLayerVideoGravity = .resizeAspect {
    didSet { if nativeGravity != oldValue { setNeedsLayout() } }
  }

  /// Where the native engine draws the picture in the view.
  var nativeVideoRect: CGRect {
    guard nativePictureSize.width > 0, nativePictureSize.height > 0 else { return bounds }
    switch nativeGravity {
    case .resize: return bounds
    case .resizeAspectFill:
      let scale = max(bounds.width / nativePictureSize.width, bounds.height / nativePictureSize.height)
      let size = CGSize(width: nativePictureSize.width * scale, height: nativePictureSize.height * scale)
      return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    default: return AVMakeRect(aspectRatio: nativePictureSize, insideRect: bounds)
    }
  }

  /// Where the picture is drawn in the view (the subtitles' canvas): the native engine's, else
  /// AVPlayer's once it knows the picture's size.
  private var pictureRect: CGRect {
    if nativeLayer == nil, let rect = avLayer?.videoRect, !rect.isEmpty { return rect }
    return nativeVideoRect
  }

  /// The subtitle canvas in pixels.
  var nativeSubtitlePixelSize: CGSize {
    let rect = pictureRect
    let scale = window?.screen.scale ?? UIScreen.main.scale
    return CGSize(width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
  }

  private var shownSubtitle: CGImage?
  private var shownSecondary: CGImage?

  /// The secondary subtitle (a second track at the top of the picture), over the primary.
  private let secondarySubtitleLayer: CALayer = {
    let layer = CALayer()
    layer.contentsGravity = .resize
    layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    return layer
  }()

  /// Shows the secondary subtitle's [image] over the picture.
  func setNativeSecondarySubtitle(_ image: CGImage?, force: Bool = false) {
    guard force || image !== shownSecondary else { return }
    shownSecondary = image
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    secondarySubtitleLayer.contents = image
    secondarySubtitleLayer.frame = pictureRect
    CATransaction.commit()
  }

  /// Shows [image] over the picture ([force]: set it even when it is the same image).
  func setNativeSubtitle(_ image: CGImage?, force: Bool = false) {
    guard force || image !== shownSubtitle else { return }
    shownSubtitle = image
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    subtitleLayer.contents = image
    subtitleLayer.frame = subtitleFrame
    CATransaction.commit()
  }

  // MARK: Subtitles above the controls

  /// The bottom of the window, in points, that the player's controls cover while they show (0
  /// while they are hidden).
  private var controlsInset: CGFloat = 0

  /// The controls' fade curve (ease-out cubic), which the subtitles move with.
  private static let liftTiming = CAMediaTimingFunction(controlPoints: 0.215, 0.61, 0.355, 1)

  /// The primary subtitles' canvas: the picture, moved up by as much as the controls cover of its
  /// bottom, so a line at the bottom of the picture sits just above them. A picture that ends above
  /// the controls (portrait) keeps its subtitles in place. Only the canvas moves; the subtitles keep
  /// their size and style. The secondary subtitle, at the top, stays.
  private var subtitleFrame: CGRect {
    let rect = pictureRect
    guard controlsInset > 0, let window else { return rect }
    // Measured in the window, so a picture boxed to a ratio, zoomed or turned on screen lifts by
    // what the controls really cover, and moves up on screen.
    let covered = convert(rect, to: nil).maxY - (window.bounds.height - controlsInset)
    guard covered > 0 else { return rect }
    let origin = convert(CGPoint.zero, from: nil)
    let up = convert(CGPoint(x: 0, y: -covered), from: nil)
    return rect.offsetBy(dx: up.x - origin.x, dy: up.y - origin.y)
  }

  /// The controls now cover [inset] points of the window's bottom: the subtitles move above them
  /// (or back down) over [animation] seconds.
  func setControlsInset(_ inset: CGFloat, animation: TimeInterval) {
    guard inset != controlsInset else { return }
    controlsInset = inset
    let from = subtitleLayer.presentation()?.position ?? subtitleLayer.position
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    subtitleLayer.frame = subtitleFrame
    CATransaction.commit()
    let to = subtitleLayer.position
    guard animation > 0, from != to, subtitleLayer.superlayer != nil else { return }
    let move = CABasicAnimation(keyPath: "position")
    move.fromValue = NSValue(cgPoint: from)
    move.toValue = NSValue(cgPoint: to)
    move.duration = animation
    move.timingFunction = Self.liftTiming
    subtitleLayer.add(move, forKey: "lift")
  }

  func showNative(_ layer: CALayer) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if nativeLayer !== layer {
      nativeLayer?.removeFromSuperlayer()
      nativeLayer = layer
      layer.frame = bounds
      self.layer.addSublayer(layer)
    }
    subtitleLayer.removeFromSuperlayer()
    self.layer.addSublayer(subtitleLayer)
    secondarySubtitleLayer.removeFromSuperlayer()
    self.layer.addSublayer(secondarySubtitleLayer)
    CATransaction.commit()
    setNeedsLayout()
  }

  func hideNative(_ layer: CALayer) {
    guard nativeLayer === layer else { return }
    layer.removeFromSuperlayer()
    nativeLayer = nil
    subtitleLayer.contents = nil
    shownSubtitle = nil
    subtitleLayer.removeFromSuperlayer()
    secondarySubtitleLayer.contents = nil
    secondarySubtitleLayer.removeFromSuperlayer()
    shownSecondary = nil
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    avLayer?.frame = bounds
    nativeLayer?.frame = bounds
    subtitleLayer.frame = subtitleFrame
    secondarySubtitleLayer.frame = pictureRect
    CATransaction.commit()
    // Captions are drawn for the picture's size: again when it changes (rotation, gravity).
    if !captions.isEmpty, nativeSubtitlePixelSize != captionPixels { drawCaptions() }
  }
}

final class AvPlayerSession: NSObject {
  let playerId: Int64
  let player = AVPlayer()
  /// Persistent AVPlayerLayer owned by this session so Picture in Picture keeps the exact same
  /// layer across in-app screen transitions and morphs seamlessly back into `/player` on restore.
  private let playerLayer: AVPlayerLayer
  private weak var sink: AvStateSink?

  // The current item and what Dart asked of it.
  private var item: AVPlayerItem?
  private var isLocal = false
  private var generation = 0
  private var readyHandled = false
  private var error: AvMappedError?
  private var ended = false
  /// Set while a play at the very end seeks back to the start (see rateChanged).
  private var restartingFromEnd = false
  private var startedOnce = false
  private var wantsPlay = false
  private var pendingSeekMs: Int64?
  private var desiredRate: Float = 1
  private var tracks: [AvTrackMsg] = []
  private var audibleGroup: AVMediaSelectionGroup?
  private var legibleGroup: AVMediaSelectionGroup?
  private var videoTransform: CGAffineTransform = .identity

  // Observation.
  private var playerObservations: [NSKeyValueObservation] = []
  private var itemObservations: [NSKeyValueObservation] = []
  private var itemTokens: [NSObjectProtocol] = []
  private var appTokens: [NSObjectProtocol] = []
  private var timeObserver: Any?
  private var pushScheduled = false
  private var disposed = false

  // Surface and Picture in Picture.
  private weak var surface: AvPlayerLayerView?
  /// What the controls cover of the window's bottom, kept for a surface attached later.
  private var controlsInset: CGFloat = 0
  /// AVPlayer's captions taken over from iOS (see updateCaptionOutput), and the cues showing now.
  private var captionOutput: AVPlayerItemLegibleOutput?
  private var captions: [NSAttributedString] = []
  private var pipController: AVPictureInPictureController?
  private var pipObservation: NSKeyValueObservation?
  private var pipActive = false
  private var pipStarting = false
  private var restoringFromPip = false
  private var pipRestoreCompletion: ((Bool) -> Void)?
  private var resumeAfterPipRestore = false
  private var autoPip = true
  private var gravity: AVLayerVideoGravity = .resizeAspect
  private var layerDetachedForBackground = false
  /// The item generation whose PiP controller was already rebuilt once for not becoming possible.
  private var pipRebuiltFor = -1
  /// Restarts after a refused PiP start (another app held it).
  private var pipStartRetries = 0

  /// The native engine playing the current file (a container it reads, with video it decodes in
  /// hardware), if any;
  /// every call goes to it while it is set (docs/v1.2/player/NATIVE_ENGINE.md).
  private var native: NativePlayer?
  /// The AVPlayer file's statistics (set once its tracks load).
  private var avMediaInfo: AvMediaInfoMsg?
  /// The native engine's user settings, kept across files (each file gets a new NativePlayer).
  private let nativeSettings = NativePlayerSettings()

  /// That file on an AirPlay TV through Dovo's own HLS stream (NativeAirPlayCast); every call goes
  /// to it while it is set.
  private var cast: NativeAirPlayCast?

  init(playerId: Int64, sink: AvStateSink?) {
    self.playerId = playerId
    self.sink = sink
    self.playerLayer = AVPlayerLayer(player: player)
    super.init()
    playerLayer.backgroundColor = UIColor.black.cgColor
    playerLayer.videoGravity = gravity
    player.automaticallyWaitsToMinimizeStalling = true
    player.preventsDisplaySleepDuringVideoPlayback = true
    player.allowsExternalPlayback = true
    player.usesExternalPlaybackWhileExternalScreenIsActive = true
    player.actionAtItemEnd = .pause
    observePlayer()
    observeApp()
  }

  // MARK: - Opening

  /// Opens [request]: loads the asset's keys, refuses what AVFoundation can't play (`unsupported`,
  /// so the hybrid hands over to libmpv), then plays the item. Returns once the item is installed
  /// or refused; errors arrive in the state, never as a thrown error.
  @MainActor
  func open(_ request: AvOpenRequest) async {
    generation += 1
    let gen = generation
    if pipActive || pipStarting { stopPip() }
    resetItem()
    wantsPlay = request.autoplay
    pendingSeekMs = (request.startMs ?? 0) > 0 ? request.startMs : nil
    player.volume = Float(min(max(request.volume, 0), 1))
    player.isMuted = request.muted
    desiredRate = clampRate(Float(request.rate), item: nil)
    guard let url = AvCanPlayProbe.url(from: request.url) else {
      fail(AvMappedError(code: .other, message: "invalid url"))
      return
    }
    isLocal = request.isLocalFile || url.isFileURL
    HttpLinkHeaders.register(request.headers, for: url)
    // Without libmpv every file AVPlayer can't play comes here forced; the readers sniff the bytes.
    if request.forceNative == true || NativeProbe.isCandidate(url) {
      await openNative(request, url: url, generation: gen)
      return
    }
    // An MP4 / MOV that AVPlayer refuses opens in the native engine (when the hybrid has it on).
    let fallback = request.nativeFallback == true && NativeProbe.isFallbackCandidate(url)
    pendingOpen = true
    pushNow() // loading

    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
    let keys = ["playable", "hasProtectedContent", "tracks", "duration",
                "availableMediaCharacteristicsWithMediaSelectionOptions"]
    await Self.load(asset, keys: keys)
    guard gen == generation, !disposed else { return }
    for key in keys {
      var loadError: NSError?
      if asset.statusOfValue(forKey: key, error: &loadError) != .loaded {
        // A local file AVFoundation can't load is a format it doesn't know; a link's failure may be
        // the network, which the native engine wouldn't get past either.
        if fallback, url.isFileURL { return await refuse("\(key) not loaded", fallback: true, request, url, gen) }
        fail(loadError.map { AvErrorMapper.map($0, isLocal: isLocal) }
          ?? AvMappedError(code: .other, message: "\(key) not loaded"))
        return
      }
    }
    if !asset.isPlayable { return await refuse("not playable", fallback: fallback, request, url, gen) }
    if asset.hasProtectedContent { return fail(.unsupported("protected")) }
    let hls = AvCanPlayProbe.isHls(url)
    if asset.tracks.isEmpty && !hls { return await refuse("no tracks", fallback: fallback, request, url, gen) }

    // A track AVFoundation lists but can't decode (DTS audio, an unsupported video profile) would
    // play silent or black: the native engine (MP4 / MOV) or libmpv plays it instead.
    let video = asset.tracks(withMediaType: .video)
    let audio = asset.tracks(withMediaType: .audio)
    if !(video.isEmpty && audio.isEmpty) {
      await Self.load(video + audio, keys: ["playable", "decodable", "preferredTransform"])
      guard gen == generation, !disposed else { return }
      if !video.isEmpty && !video.contains(where: { $0.isPlayable && $0.isDecodable }) {
        return await refuse("video track not decodable", fallback: fallback, request, url, gen)
      }
      if !audio.isEmpty && !audio.contains(where: { $0.isPlayable && $0.isDecodable }) {
        return await refuse("audio track not decodable", fallback: fallback, request, url, gen)
      }
      videoTransform = video.first?.preferredTransform ?? .identity
    }

    avMediaInfo = Self.mediaInfo(asset: asset, url: url, video: video.first, audio: audio.first)
    audibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
    legibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    let item = AVPlayerItem(asset: asset)
    // Good speech at other rates for less work than the spectral algorithm.
    item.audioTimePitchAlgorithm = .timeDomain
    self.item = item
    pendingOpen = false
    observeItem(item)
    updateCaptionOutput()
    player.replaceCurrentItem(with: item)
    pushNow()
  }

  /// What AVPlayer refused: the native engine with [fallback] (its own reader; `unsupported` when it
  /// can't play it either, so the hybrid hands over to libmpv), else `unsupported` at once.
  @MainActor
  private func refuse(_ reason: String, fallback: Bool, _ request: AvOpenRequest, _ url: URL, _ gen: Int) async {
    guard fallback else { return fail(.unsupported(reason)) }
    pendingOpen = false
    await openNative(request, url: url, generation: gen)
  }

  /// Plays [url] with the native engine; a file it can't play fails `unsupported`, so the hybrid
  /// hands it to libmpv.
  @MainActor
  private func openNative(_ request: AvOpenRequest, url: URL, generation gen: Int) async {
    // The AVPlayerLayer stays hidden while the native layer owns the surface and PiP.
    finishPipRestore(false)
    dropPipController()
    surface?.hideAvLayer(playerLayer)
    let player = NativePlayer(
      settings: nativeSettings,
      onChange: { [weak self] in self?.scheduleState() },
      onRestorePip: { [weak self] in
        guard let self else { return }
        self.sink?.restorePip(playerId: self.playerId) { [weak self] in
          self?.finishPipRestore(false)
        }
      }
    )
    player.setAutoPip(autoPip)
    native = player
    if let surface { player.attach(surface, gravity: gravity, inWindow: surface.window != nil) }
    var openReq = NativePlayerOpenRequest(request)
    openReq.autoplay = wantsPlay
    let ok = await player.open(openReq, url: url)
    guard gen == generation, !disposed, native === player else {
      player.dispose()
      return
    }
    if !ok {
      let failure = player.openFailure
      player.dispose()
      native = nil
      if let view = surface { relinkAvPlayer(view) }
      if failure == .encrypted { return fail(AvMappedError(code: .encrypted, message: DiscError.encrypted.message)) }
      if let failure { return fail(AvMappedError(code: .other, message: failure.message)) }
      fail(.unsupported("native: not playable"))
      return
    }
    if !wantsPlay {
      player.pause()
    }
    pushNow()
    airPlayRouteChanged() // already on an AirPlay route
  }

  /// A native-engine file goes to the TV while an AirPlay route is on, and comes back when it ends.
  private func airPlayRouteChanged() {
    if let cast { return cast.routeChanged() }
    guard let native, player.allowsExternalPlayback, NativeAirPlayCast.shouldCast(native) else { return }
    let made = NativeAirPlayCast(player: player, native: native, onChange: { [weak self] in self?.scheduleState() },
                                 onEnd: { [weak self] _ in
                                   self?.cast = nil
                                   self?.scheduleState()
                                 })
    cast = made
    made?.start()
  }

  /// Loads [keys] of every value in [loadables], resuming on the main thread.
  @MainActor
  private static func load(_ loadables: [AVAsynchronousKeyValueLoading], keys: [String]) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let group = DispatchGroup()
      for loadable in loadables {
        group.enter()
        loadable.loadValuesAsynchronously(forKeys: keys) { group.leave() }
      }
      group.notify(queue: .main) { continuation.resume() }
    }
  }

  @MainActor
  private static func load(_ asset: AVAsset, keys: [String]) async {
    await load([asset], keys: keys)
  }

  /// Drops the current item and everything learned about it.
  private func resetItem() {
    cast?.cancel()
    cast = nil
    if let native {
      native.dispose()
      self.native = nil
      // The surface was attached while the native engine had it (its AVPlayerLayer never got the
      // player): give it back to AVPlayer now, or the next AVPlayer file plays sound over a blank
      // layer until the screen is opened again.
      if let view = surface { relinkAvPlayer(view) }
    }
    for o in itemObservations { o.invalidate() }
    itemObservations = []
    for t in itemTokens { NotificationCenter.default.removeObserver(t) }
    itemTokens = []
    removeTimeObserver()
    dropCaptionOutput()
    if item != nil { player.replaceCurrentItem(with: nil) }
    item = nil
    readyHandled = false
    pendingOpen = false
    error = nil
    ended = false
    restartingFromEnd = false
    startedOnce = false
    pendingSeekMs = nil
    tracks = []
    audibleGroup = nil
    legibleGroup = nil
    videoTransform = .identity
    avMediaInfo = nil
  }

  /// Ends the current item with [mapped] (the hybrid hands `unsupported` and `decode` to libmpv).
  private func fail(_ mapped: AvMappedError) {
    error = mapped
    pendingOpen = false
    wantsPlay = false
    player.pause()
    pushNow()
  }

  // MARK: - Observation

  private func observePlayer() {
    playerObservations = [
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
        nativeOnMain { self?.timeControlChanged() }
      },
      player.observe(\.rate, options: [.new]) { [weak self] _, _ in
        nativeOnMain { self?.rateChanged() }
      },
      player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
        nativeOnMain {
          self?.rebuildTracks()
          self?.updateCaptionOutput()
          self?.scheduleState()
        }
      },
      player.observe(\.status, options: [.new]) { [weak self] player, _ in
        nativeOnMain {
          guard let self, player.status == .failed else { return }
          if let cast = self.cast { return cast.end(.failed) }
          self.fail(player.error.map { AvErrorMapper.map($0, isLocal: self.isLocal) }
            ?? AvMappedError(code: .other, message: "player failed"))
        }
      },
    ]
  }

  private func observeItem(_ item: AVPlayerItem) {
    itemObservations = [
      item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
        nativeOnMain {
          guard let self, let item, item === self.item else { return }
          self.itemStatusChanged(item)
        }
      },
      item.observe(\.presentationSize, options: [.new]) { [weak self] _, _ in
        nativeOnMain {
          // The picture's rect (the captions' canvas) is known now.
          self?.surface?.setNeedsLayout()
          self?.scheduleState()
        }
      },
      item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
        // While playing the 250 ms tick carries the buffer; paused, report it as it grows.
        nativeOnMain {
          guard let self, self.player.timeControlStatus != .playing else { return }
          self.scheduleState()
        }
      },
      item.observe(\.tracks, options: [.new]) { [weak self, weak item] _, _ in
        nativeOnMain {
          guard let self, let item, item === self.item else { return }
          self.rebuildTracks()
          self.scheduleState()
        }
      },
    ]
    let center = NotificationCenter.default
    itemTokens = [
      center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
        guard let self, !self.restartingFromEnd else { return }
        self.ended = true
        self.wantsPlay = false
        self.pushNow()
      },
      center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
        guard let self else { return }
        let underlying = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        self.fail(underlying.map { AvErrorMapper.map($0, isLocal: self.isLocal) }
          ?? AvMappedError(code: .other, message: "failed to play to end"))
      },
      center.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
        self?.pushNow()
      },
      center.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self] _ in
        self?.rebuildTracks()
        self?.scheduleState()
      },
    ]
  }

  private func observeApp() {
    let center = NotificationCenter.default
    appTokens = [
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.enteredBackground()
      },
      center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.enteringForeground()
      },
      // Dovo's Picture in Picture comes first (owner 2026-11-25): while a video plays, the playback
      // session is claimed again as the app comes forward and just before it leaves, so iOS hands
      // PiP to Dovo even when another app had it.
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.claimPipPriority()
      },
      center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.claimPipPriority()
      },
      center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
        self?.airPlayRouteChanged()
        self?.scheduleState()
      },
    ]
  }

  private func itemStatusChanged(_ item: AVPlayerItem) {
    switch item.status {
    case .readyToPlay:
      guard !readyHandled else { return scheduleState() }
      readyHandled = true
      desiredRate = clampRate(desiredRate, item: item)
      rebuildTracks()
      ensurePipController()
      if let start = pendingSeekMs {
        pendingSeekMs = nil
        let gen = generation
        player.seek(to: Self.time(start), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
          nativeOnMain {
            guard let self, gen == self.generation else { return }
            if self.wantsPlay { self.startPlayback() } else { self.pushNow() }
          }
        }
        pushNow()
      } else if wantsPlay {
        startPlayback()
      } else {
        pushNow()
      }
    case .failed:
      fail(item.error.map { AvErrorMapper.map($0, isLocal: isLocal) }
        ?? AvMappedError(code: .other, message: "item failed"))
    default:
      scheduleState()
    }
  }

  private func timeControlChanged() {
    if player.timeControlStatus == .playing {
      startedOnce = true
      ended = false
      addTimeObserver()
      recheckPipSoon()
    } else {
      removeTimeObserver()
    }
    scheduleState()
  }

  /// Picture in Picture's play button sets the rate directly. At the end of the video that would
  /// stay on the last frame, so it starts again from the beginning, as Play does.
  private func rateChanged() {
    if player.rate != 0, cast == nil, native == nil, let item, item.status == .readyToPlay,
       item.duration.isNumeric, item.duration.seconds > 0,
       item.currentTime().seconds >= item.duration.seconds - 0.05 {
      ended = false
      wantsPlay = true
      restartingFromEnd = true
      item.seek(to: .zero) { [weak self] finished in
        nativeOnMain {
          guard let self, self.restartingFromEnd else { return }
          self.restartingFromEnd = false
          if finished, self.player.rate == 0 { self.player.rate = self.desiredRate }
          self.scheduleState()
        }
      }
    }
    scheduleState()
  }

  private func addTimeObserver() {
    guard timeObserver == nil else { return }
    let interval = CMTime(value: 250, timescale: 1000)
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      self?.pushNow()
    }
  }

  private func removeTimeObserver() {
    guard let observer = timeObserver else { return }
    player.removeTimeObserver(observer)
    timeObserver = nil
  }

  // MARK: - Transport

  private var isItemReady: Bool { item?.status == .readyToPlay && readyHandled }

  func play() {
    if let cast { return cast.play() }
    if let native { return native.play() }
    wantsPlay = true
    guard isItemReady, pendingSeekMs == nil else { return }
    startPlayback()
  }

  private func startPlayback() {
    guard let item else { return }
    NativeAudioSessionGate.activate()
    // In the background without Picture in Picture a layer would pause the player again: play the
    // sound alone (e.g. play from the lock screen, or after automatic PiP did not start).
    if !(pipActive || pipStarting), UIApplication.shared.applicationState == .background {
      detachForBackground()
    }
    if ended {
      ended = false
      item.seek(to: .zero, completionHandler: nil)
    }
    if #available(iOS 16.0, *) { player.defaultRate = desiredRate }
    // A non-zero rate plays, waiting to minimise stalls (automaticallyWaitsToMinimizeStalling).
    player.rate = desiredRate
    scheduleState()
  }

  func pause() {
    resumeAfterPipRestore = false
    restartingFromEnd = false
    if let cast { return cast.pause() }
    if let native { return native.pause() }
    wantsPlay = false
    player.pause()
    scheduleState()
  }

  /// Seeks to [positionMs]; before the item is ready the seek waits for it.
  @MainActor
  func seek(positionMs: Int64, exact: Bool) async {
    if let cast { return await cast.seek(positionMs: positionMs, exact: exact) }
    if let native { return await native.seek(positionMs: positionMs, exact: exact) }
    guard item != nil else { return }
    let target = max(0, positionMs)
    guard isItemReady else {
      pendingSeekMs = target
      return
    }
    ended = false
    let tolerance: CMTime = exact ? .zero : .positiveInfinity
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      player.seek(to: Self.time(target), toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
        DispatchQueue.main.async { continuation.resume() }
      }
    }
    if disposed { return }
    pushNow()
  }

  func setRate(_ rate: Double) {
    if let cast { return cast.setRate(rate) }
    if let native { return native.setRate(rate) }
    desiredRate = clampRate(Float(rate), item: item)
    if player.timeControlStatus != .paused || player.rate != 0 {
      if #available(iOS 16.0, *) { player.defaultRate = desiredRate }
      player.rate = desiredRate
    }
    scheduleState()
  }

  /// [rate] within what AVPlayer and the item allow.
  private func clampRate(_ rate: Float, item: AVPlayerItem?) -> Float {
    var r = rate.isFinite && rate > 0 ? min(max(rate, 0.25), 4) : 1
    if let item {
      if r > 2, !item.canPlayFastForward { r = 2 }
      if r < 1, !item.canPlaySlowForward { r = 1 }
    }
    return r
  }

  // MARK: - Native engine only (the hybrid reopens an AVPlayer file there first)

  func setAudioDelay(ms: Int64) {
    nativeSettings.audioDelayMs = ms
    guard let native else { return }
    Task { @MainActor in await native.setAudioDelay(ms: ms) }
  }

  @MainActor
  func setSubtitleDelay(ms: Int64) {
    nativeSettings.subtitleDelayMs = ms
    native?.setSubtitleDelay(ms: ms)
  }

  func setAudioFilter(_ msg: AvAudioFilterMsg) {
    let filter = NativeAudioFilter(bandFrequencies: msg.bandFrequencies.map { Int($0) }, bandGainsDb: msg.bandGainsDb,
                                   nightMode: msg.nightMode, loudnessNormalization: msg.loudnessNormalization,
                                   downmix: msg.downmix)
    nativeSettings.audioFilter = filter
    native?.setAudioFilter(filter)
  }

  func setVideoAdjust(_ msg: AvVideoAdjustMsg) {
    let adjust = NativeVideoAdjust(brightness: msg.brightness, contrast: msg.contrast, saturation: msg.saturation,
                                   gamma: msg.gamma, hue: msg.hue)
    nativeSettings.videoAdjust = adjust
    native?.setVideoAdjust(adjust)
  }

  @MainActor
  func setSecondarySubtitle(_ trackId: String?) { native?.selectSecondarySubtitle(trackId) }

  func setDeinterlace(_ on: Bool) {
    nativeSettings.forceDeinterlace = on
    native?.setDeinterlace(on)
  }

  @MainActor
  func setSubtitleStyle(_ msg: AvSubtitleStyleMsg) {
    let style = NativeSubtitleStyle(fontFamily: msg.fontFamily, fontSize: msg.fontSize, fontColor: msg.fontColor,
                                    borderColor: msg.borderColor, borderSize: msg.borderSize,
                                    backgroundColor: msg.backgroundColor, shadowOffset: msg.shadowOffset,
                                    verticalPosition: msg.verticalPosition, scale: msg.scale,
                                    overrideAss: msg.overrideAss)
    nativeSettings.subtitleStyle = style
    native?.setSubtitleStyle(style)
  }

  @MainActor
  func addSubtitleFile(_ path: String) -> Bool {
    guard let native, let url = AvCanPlayProbe.url(from: path), url.isFileURL else { return false }
    return native.addSubtitleFile(url)
  }

  func setVolume(_ volume: Double) {
    if let cast { return cast.setVolume(volume) }
    nativeSettings.volume = min(max(volume, 0), 3)
    if let native { return native.setVolume(volume) }
    player.volume = Float(min(max(volume, 0), 1))
    scheduleState()
  }

  func setMuted(_ muted: Bool) {
    if let cast { return cast.setMuted(muted) }
    if let native { return native.setMuted(muted) }
    player.isMuted = muted
    scheduleState()
  }

  func stop() {
    generation += 1
    wantsPlay = false
    finishPipRestore(false)
    resumeAfterPipRestore = false
    player.pause()
    resetItem()
    pushNow()
  }

  func stepFrames(_ count: Int64) {
    if let cast, cast.switched { return cast.stepFrames(count) } // exact seeks on the TV
    if let native { return native.stepFrames(count) }
    guard let item, isItemReady, count != 0 else { return }
    wantsPlay = false
    player.pause()
    if (count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward) {
      item.step(byCount: Int(max(min(count, 1000), -1000)))
    }
    // Stepping moves the time without a KVO change: report it once the frame is shown.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.pushNow() }
  }

  // MARK: - Tracks

  /// The tracks from the asset's media-selection groups (audible, legible), each id the option's
  /// index in its group; audio without a group lists the asset's audio tracks.
  private func rebuildTracks() {
    guard let item else {
      audibleGroup = nil
      legibleGroup = nil
      tracks = []
      return
    }
    let asset = item.asset
    audibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
    legibleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    var out: [AvTrackMsg] = []
    for (i, _) in asset.tracks(withMediaType: .video).enumerated() {
      out.append(AvTrackMsg(id: "\(i)", kind: "video", selected: i == 0, title: nil, language: nil))
    }
    let assetAudioTracks = asset.tracks(withMediaType: .audio)
    let selection = item.currentMediaSelection
    if let group = audibleGroup {
      let chosen = selection.selectedMediaOption(in: group)
      let matchAssetTracks = group.options.count == assetAudioTracks.count
      for (i, option) in group.options.enumerated() {
        let assetTrack = matchAssetTracks ? assetAudioTracks[i] : nil
        out.append(Self.track(option, id: i, kind: "audio", selected: option == chosen, assetTrack: assetTrack))
      }
    } else {
      let itemAudioTracks = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
      if !itemAudioTracks.isEmpty {
        let hasEnabled = itemAudioTracks.contains(where: \.isEnabled)
        for (i, itemTrack) in itemAudioTracks.enumerated() {
          out.append(Self.fallbackAudioTrack(itemTrack.assetTrack, id: i, selected: hasEnabled ? itemTrack.isEnabled : i == 0))
        }
      } else {
        for (i, assetTrack) in assetAudioTracks.enumerated() {
          out.append(Self.fallbackAudioTrack(assetTrack, id: i, selected: i == 0))
        }
      }
    }
    if let group = legibleGroup {
      let chosen = selection.selectedMediaOption(in: group)
      for (i, option) in group.options.enumerated() {
        out.append(Self.track(option, id: i, kind: "subtitle", selected: option == chosen))
      }
    }
    tracks = out
  }

  private static func audioChannelLayout(_ track: AVAssetTrack?) -> String? {
    guard let desc = track?.formatDescriptions.first else { return nil }
    let audioFormat = desc as! CMAudioFormatDescription
    guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee else { return nil }
    return NativeMediaNames.channels(Int(asbd.mChannelsPerFrame))
  }

  private static func track(_ option: AVMediaSelectionOption, id: Int, kind: String, selected: Bool,
                            assetTrack: AVAssetTrack? = nil) -> AvTrackMsg {
    let language = option.extendedLanguageTag ?? option.locale?.identifier
    let title = option.displayName.isEmpty ? nil : option.displayName
    let isForced = kind == "subtitle" && option.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
    var chars: [String] = []
    if kind == "audio", option.hasMediaCharacteristic(.describesVideoForAccessibility) {
      chars.append("Audio Description")
    }
    if kind == "subtitle",
       option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility)
        || option.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility) {
      chars.append("SDH")
    }
    return AvTrackMsg(
      id: "\(id)",
      kind: kind,
      selected: selected,
      title: title,
      language: language,
      languageName: NativeMediaNames.localizedLanguage(language),
      channelLayout: kind == "audio" ? audioChannelLayout(assetTrack) : nil,
      isForced: isForced ? true : nil,
      characteristics: chars.isEmpty ? nil : chars
    )
  }

  private static func fallbackAudioTrack(_ track: AVAssetTrack?, id: Int, selected: Bool) -> AvTrackMsg {
    let language = track?.extendedLanguageTag ?? track?.languageCode
    let metaTitle = track.flatMap {
      AVMetadataItem.metadataItems(from: $0.commonMetadata, filteredByIdentifier: .commonIdentifierTitle)
        .first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let localized = NativeMediaNames.localizedLanguage(language)
    let title = (metaTitle?.isEmpty == false ? metaTitle : nil) ?? localized
    return AvTrackMsg(
      id: "\(id)",
      kind: "audio",
      selected: selected,
      title: title,
      language: language,
      languageName: localized,
      channelLayout: audioChannelLayout(track),
      isForced: nil,
      characteristics: nil
    )
  }

  /// Selects track [trackId] of [kind] through its media-selection group; a null subtitle id
  /// turns subtitles off (audio ignores null).
  func selectTrack(kind: String, trackId: String?) {
    if let cast { return cast.selectTrack(kind: kind, trackId: trackId) }
    if let native { return native.selectTrack(kind: kind, trackId: trackId) }
    guard let item else { return }
    rebuildTracks()
    let group: AVMediaSelectionGroup?
    switch kind {
    case "audio": group = audibleGroup
    case "subtitle": group = legibleGroup
    default: return
    }
    if let group {
      if let trackId {
        guard let index = Int(trackId), group.options.indices.contains(index) else { return }
        item.select(group.options[index], in: group)
      } else if kind == "subtitle" {
        if group.allowsEmptySelection { item.select(nil, in: group) }
      } else {
        return
      }
      // The old track's cue goes at once; the new one's arrive from the output (none when Off).
      if kind == "subtitle" { showCaptions([]) }
    } else if kind == "audio", let trackId, let index = Int(trackId) {
      let audioTracks = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
      guard audioTracks.indices.contains(index) else { return }
      for (i, t) in audioTracks.enumerated() { t.isEnabled = (i == index) }
    } else {
      return
    }
    rebuildTracks()
    pushNow()
  }

  // MARK: - Snapshot

  private static let ciContext = CIContext(options: [.cacheIntermediates: false])

  /// The current frame as PNG (upright), or nil. The video output is attached only while this runs;
  /// a paused player re-renders its frame with an exact seek to where it is.
  @MainActor
  func snapshot() async -> Data? {
    if let cast, cast.switched { return await cast.snapshot() } // the TV's frame, from the file
    if let native { return await native.snapshot() }
    guard let item, isItemReady, !item.presentationSize.equalTo(.zero) else { return nil }
    // Not while Picture in Picture is taking the picture over (the player screen asks for a frame
    // as the app leaves): an output added to the item mid-transition is not worth the risk.
    guard !pipStarting else { return nil }
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ])
    item.add(output)
    defer { item.remove(output) }
    if player.timeControlStatus != .playing {
      let now = item.currentTime()
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        item.seek(to: now, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
          DispatchQueue.main.async { continuation.resume() }
        }
      }
    }
    var buffer: CVPixelBuffer?
    for _ in 0..<15 {
      guard item === self.item else { return nil }
      let playing = player.timeControlStatus == .playing
      let time = playing ? output.itemTime(forHostTime: CACurrentMediaTime()) : item.currentTime()
      if output.hasNewPixelBuffer(forItemTime: time) || !playing {
        buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
      }
      if buffer != nil { break }
      try? await Task.sleep(nanoseconds: 33_000_000)
    }
    guard let pixels = buffer else { return await generatedFrame(of: item) }
    let frame = AvFrame(pixels: pixels)
    let orientation = Self.orientation(of: videoTransform)
    return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      DispatchQueue.global(qos: .userInitiated).async {
        let image = CIImage(cvPixelBuffer: frame.pixels).oriented(orientation)
        var png: Data?
        if let cg = Self.ciContext.createCGImage(image, from: image.extent) {
          png = UIImage(cgImage: cg).pngData()
        }
        DispatchQueue.main.async { continuation.resume(returning: png) }
      }
    }
  }

  /// The frame at the playhead read from the asset itself, for when the live video output gives
  /// none (a paused item that has not rendered into a new output yet): exact time, upright, PNG.
  private func generatedFrame(of item: AVPlayerItem) async -> Data? {
    let generator = AVAssetImageGenerator(asset: item.asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let time = NSValue(time: item.currentTime())
    return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      // The callback form works from iOS 15 (the async `image(at:)` needs iOS 16).
      generator.generateCGImagesAsynchronously(forTimes: [time]) { _, cg, _, _, _ in
        let png = cg.flatMap { UIImage(cgImage: $0).pngData() }
        DispatchQueue.main.async { continuation.resume(returning: png) }
      }
    }
  }

  /// The image orientation that turns decoded frames upright for a track's preferred transform.
  private static func orientation(of t: CGAffineTransform) -> CGImagePropertyOrientation {
    switch (t.a, t.b, t.c, t.d) {
    case (0, 1, -1, 0): return .right
    case (0, -1, 1, 0): return .left
    case (-1, 0, 0, -1): return .down
    default: return .up
    }
  }

  // MARK: - Surface and Picture in Picture

  /// Shows the player in [view] with [gravityName] using the session's persistent layer so Picture
  /// in Picture stays attached to the exact same layer across in-app screen transitions.
  func attach(_ view: AvPlayerLayerView, gravityName: String) {
    gravity = Self.gravity(gravityName)
    surface = view
    view.setControlsInset(controlsInset, animation: 0)
    view.setCaptions(captions)
    view.onWindowChange = { [weak self, weak view] in
      guard let self, let view else { return }
      self.surfaceWindowChanged(view)
    }
    if let native {
      native.attach(view, gravity: gravity, inWindow: view.window != nil)
      if view.window != nil { native.surfaceDidEnterWindow() }
      scheduleState()
      return
    }
    layerDetachedForBackground = false
    playerLayer.videoGravity = gravity
    if playerLayer.player !== player { playerLayer.player = player }
    view.showAvLayer(playerLayer)
    if !(pipActive || pipStarting) { makePipController() }
    if view.window != nil { completePendingPipRestoreIfReady() }
    scheduleState()
  }

  /// Connects AVPlayer's persistent layer to [view] (after a native-engine file let the surface
  /// go), with the window handler and Picture in Picture controller.
  private func relinkAvPlayer(_ view: AvPlayerLayerView) {
    playerLayer.videoGravity = gravity
    if !layerDetachedForBackground, playerLayer.player !== player { playerLayer.player = player }
    view.showAvLayer(playerLayer)
    view.onWindowChange = { [weak self, weak view] in
      guard let self, let view else { return }
      self.surfaceWindowChanged(view)
    }
    if !(pipActive || pipStarting) { makePipController() }
    if view.window != nil { completePendingPipRestoreIfReady() }
  }

  /// [view] entered or left a window. Flutter adds a platform view to its window on the first
  /// composited frame after `attach`; complete any pending PiP restore at that exact moment so
  /// AVKit morphs directly into the live window layer without pausing.
  private func surfaceWindowChanged(_ view: AvPlayerLayerView) {
    guard surface === view else { return }
    if let native {
      if view.window != nil {
        native.surfaceDidEnterWindow()
      } else {
        native.surfaceDidLeaveWindow()
      }
      scheduleState()
      return
    }
    if view.window != nil {
      completePendingPipRestoreIfReady()
      if !(pipActive || pipStarting), pipController?.isPictureInPicturePossible != true {
        makePipController(fresh: true)
      }
    }
    scheduleState()
  }

  private func completePendingPipRestoreIfReady() {
    guard surface?.window != nil else { return }
    if pipRestoreCompletion != nil {
      surface?.layoutIfNeeded()
      finishPipRestore(true)
    }
    if resumeAfterPipRestore, !(pipActive || pipStarting) {
      resumeAfterPipRestore = false
      if player.rate == 0, !ended {
        startPlayback()
      }
    }
  }

  func finishPipRestore(_ restored: Bool) {
    if let native {
      native.finishPipRestore(restored)
    }
    guard let completion = pipRestoreCompletion else { return }
    pipRestoreCompletion = nil
    if !restored {
      restoringFromPip = false
      resumeAfterPipRestore = false
    }
    completion(restored)
  }

  /// [view] left the screen: the player lives on. Picture in Picture keeps the persistent layer
  /// attached to AVPlayer while active.
  func detach(_ view: AvPlayerLayerView) {
    native?.detach(view)
    view.onWindowChange = nil
    if surface === view || surface == nil {
      surface = nil
      if native == nil && !(pipActive || pipStarting) {
        view.hideAvLayer(playerLayer)
        dropPipController()
      }
    }
    scheduleState()
  }

  func setGravity(_ name: String) {
    gravity = Self.gravity(name)
    native?.setGravity(gravity)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playerLayer.videoGravity = gravity
    CATransaction.commit()
    // AVPlayer's picture rect, and so its captions' canvas, follows the gravity.
    surface?.setNeedsLayout()
  }

  // MARK: - Captions

  /// While the picture shows in the app, Dovo draws AVPlayer's captions (AvCaptionRenderer, in the
  /// surface's subtitle layer, so they move above the controls) from a legible output that keeps
  /// iOS from drawing them. The output follows the item's media selection, so the track chosen,
  /// Off and the forced subtitles iOS picks are what it delivers, styled as iOS would draw them
  /// (the user's caption style included). In Picture in Picture and on AirPlay or a cable the PiP
  /// window and the external screen show the player's own rendering, so iOS draws them there.
  private func updateCaptionOutput() {
    let ours = native == nil && cast == nil && !(pipActive || pipStarting) && !player.isExternalPlaybackActive
    guard ours else { return dropCaptionOutput() }
    guard captionOutput == nil, let item else { return }
    let output = AVPlayerItemLegibleOutput()
    output.suppressesPlayerRendering = true
    output.setDelegate(self, queue: .main)
    item.add(output)
    captionOutput = output
  }

  /// Hands the captions back to iOS (or drops them with the item).
  private func dropCaptionOutput() {
    if let output = captionOutput {
      output.setDelegate(nil, queue: nil)
      item?.remove(output)
      captionOutput = nil
    }
    showCaptions([])
  }

  private func showCaptions(_ cues: [NSAttributedString]) {
    captions = cues
    surface?.setCaptions(cues)
  }

  /// The player's controls cover the bottom [inset] points of the window (0: hidden); the native
  /// engine's subtitles move above them over [animation] seconds.
  func setControlsInset(_ inset: CGFloat, animation: TimeInterval) {
    controlsInset = inset
    surface?.setControlsInset(inset, animation: animation)
  }

  static func gravity(_ name: String) -> AVLayerVideoGravity {
    switch name {
    case "fill": return .resize
    case "cover": return .resizeAspectFill
    default: return .resizeAspect
    }
  }

  /// Makes [playerLayer] Picture in Picture's source; [fresh] replaces an existing controller.
  private func makePipController(fresh: Bool = false) {
    guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
    if !fresh, pipController?.playerLayer === playerLayer { return }
    dropPipController()
    // PiP is possible only under the playback category; have it before the controller exists.
    NativeAudioSessionGate.configure()
    guard let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
    controller.delegate = self
    controller.canStartPictureInPictureAutomaticallyFromInline = autoPip
    pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
      nativeOnMain { self?.scheduleState() }
    }
    pipController = controller
  }

  /// A controller for the persistent layer if there is none (e.g. dropped after leaving the screen).
  private func ensurePipController() {
    guard surface != nil, !(pipActive || pipStarting) else { return }
    if pipController == nil { makePipController() }
  }

  /// Once per item, a moment after playback starts: a controller that still can't start PiP while
  /// the layer plays on screen is made again (one made before the layer had a window can stay so).
  private func recheckPipSoon() {
    let gen = generation
    guard pipRebuiltFor != gen else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self, !self.disposed, gen == self.generation, self.pipRebuiltFor != gen else { return }
      guard self.player.timeControlStatus == .playing, !(self.pipActive || self.pipStarting) else { return }
      guard self.surface?.window != nil, self.playerLayer.player === self.player else { return }
      guard self.pipController?.isPictureInPicturePossible != true else { return }
      self.pipRebuiltFor = gen
      self.makePipController(fresh: true)
      self.scheduleState()
    }
  }

  private func dropPipController() {
    pipObservation?.invalidate()
    pipObservation = nil
    pipController?.delegate = nil
    pipController = nil
  }

  func startPip() {
    // While cast, the held native layer shows the "Playing on" card and its PiP drives the TV.
    if let native { return native.startPip() }
    guard !(pipActive || pipStarting), surface != nil else { return }
    NativeAudioSessionGate.activate()
    if layerDetachedForBackground { enteringForeground() }
    ensurePipController()
    if let controller = pipController, controller.isPictureInPicturePossible {
      controller.startPictureInPicture()
      return
    }
    // Not possible yet (another app's PiP, or a controller that never became possible): make it
    // again and keep trying for a few seconds.
    makePipController(fresh: true)
    retryPipStart(generation: generation, attempt: 0)
  }

  /// Tries to start PiP every 0.25 s for up to 3 s, until it starts or the item changes.
  private func retryPipStart(generation gen: Int, attempt: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self, !self.disposed, gen == self.generation, !(self.pipActive || self.pipStarting) else { return }
      if let controller = self.pipController, controller.isPictureInPicturePossible {
        controller.startPictureInPicture()
      } else if attempt < 11 {
        self.retryPipStart(generation: gen, attempt: attempt + 1)
      }
      self.scheduleState()
    }
  }

  /// Claims the playback session while a video plays with PiP on, so Dovo's PiP wins.
  private func claimPipPriority() {
    guard native == nil, autoPip, player.rate != 0, !(pipActive || pipStarting) else { return }
    NativeAudioSessionGate.activate()
  }

  func stopPip() {
    if let native { return native.stopPip() }
    guard pipActive || pipStarting else { return }
    pipController?.stopPictureInPicture()
  }

  func setAutoPip(_ enabled: Bool) {
    native?.setAutoPip(enabled)
    autoPip = enabled
    pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
  }

  func setAllowsExternalPlayback(_ allowed: Bool) {
    player.allowsExternalPlayback = allowed
    if allowed { airPlayRouteChanged() } else { cast?.end(.stopped) }
    scheduleState()
  }

  /// In the background a video layer pauses its player; unless Picture in Picture takes over, the
  /// layer lets go so the sound plays on (Apple QA1668). Dart pauses if background play is off.
  private func enteredBackground() {
    guard native == nil else { return }
    guard surface != nil, playerLayer.player != nil else { return }
    guard player.rate != 0, !(pipActive || pipStarting) else { return }
    if autoPip, pipController?.isPictureInPicturePossible == true {
      awaitAutomaticPip()
      return
    }
    detachForBackground()
  }

  /// iOS starts Picture in Picture by itself as the app leaves while playing, unless the system's
  /// "Start PiP Automatically" is off. Its delegate calls come at once; if none has come a moment
  /// later, iOS has paused the player for its layer: let the layer go and play the sound on (only
  /// if Dart still wants playback; with background play off the player screen pauses first).
  private func awaitAutomaticPip() {
    let gen = generation
    var task = UIBackgroundTaskIdentifier.invalid
    let end = {
      guard task != .invalid else { return }
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    task = UIApplication.shared.beginBackgroundTask(withName: "dovo.pip.fallback") { end() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      defer { end() }
      guard let self, !self.disposed, gen == self.generation else { return }
      guard !(self.pipActive || self.pipStarting),
            UIApplication.shared.applicationState == .background,
            self.playerLayer.player != nil else { return }
      self.detachForBackground()
      if self.wantsPlay { self.startPlayback() }
      self.scheduleState()
    }
  }

  /// Lets the persistent layer go so the player keeps playing in the background (sound only).
  private func detachForBackground() {
    guard playerLayer.player != nil else { return }
    playerLayer.player = nil
    layerDetachedForBackground = true
  }

  private func enteringForeground() {
    guard layerDetachedForBackground else { return }
    layerDetachedForBackground = false
    playerLayer.player = player
  }

  // MARK: - State

  /// Queues one state push for this main-queue turn (many changes, one message).
  private func scheduleState() {
    guard !pushScheduled, !disposed else { return }
    pushScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.pushScheduled = false
      self.pushNow()
    }
  }

  private func pushNow() {
    guard !disposed else { return }
    sink?.send(makeState())
  }

  private var statusName: String {
    if error != nil { return "failed" }
    guard let item else { return pendingOpen ? "loading" : "idle" }
    if item.status != .readyToPlay || !readyHandled { return "loading" }
    if ended { return "ended" }
    switch player.timeControlStatus {
    case .playing: return "playing"
    case .waitingToPlayAtSpecifiedRate: return "buffering"
    default: return startedOnce ? "paused" : "ready"
    }
  }

  /// An open is loading its asset (no item yet).
  private var pendingOpen = false

  func makeState() -> AvStateMsg {
    if let cast { return AvStateMsg(cast.makeState(playerId: playerId)) }
    if let native { return AvStateMsg(native.makeState(playerId: playerId)) }
    let item = self.item
    let ready = item?.status == .readyToPlay
    let position = item.map { nativeMs($0.currentTime()) } ?? 0
    var duration: Int64 = 0
    var live = false
    if let item, ready {
      if item.duration.isIndefinite { live = true } else { duration = nativeMs(item.duration) }
    }
    var buffered: Int64 = 0
    if let item {
      let now = item.currentTime()
      for value in item.loadedTimeRanges {
        let range = value.timeRangeValue
        // The range holding the playhead (its end included), else the next one ahead.
        if range.end >= now {
          buffered = nativeMs(range.end)
          break
        }
      }
    }
    let size = item?.presentationSize ?? .zero
    let external = player.isExternalPlaybackActive
    let routeName = external
      ? AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.portName
      : nil
    let pipPossible = ready && surface != nil && (pipController?.isPictureInPicturePossible ?? false)
    return AvStateMsg(
      playerId: playerId,
      status: statusName,
      positionMs: position,
      durationMs: duration,
      bufferedMs: buffered,
      rate: Double(desiredRate),
      volume: Double(player.volume),
      muted: player.isMuted,
      width: Int64(size.width.rounded()),
      height: Int64(size.height.rounded()),
      isLive: live,
      pipPossible: pipPossible,
      // Starting counts: the player screen must not treat the picture as gone while iOS takes it.
      pipActive: pipActive || pipStarting,
      externalPlaybackActive: external,
      externalRouteName: routeName,
      tracks: tracks,
      errorCode: error?.code.rawValue,
      errorMessage: error?.message,
      info: currentAvMediaInfo
    )
  }

  /// The statistics of the AVPlayer file, with what the access log knows about playback.
  private var currentAvMediaInfo: AvMediaInfoMsg? {
    guard var info = avMediaInfo else { return nil }
    if let event = item?.accessLog()?.events.last {
      info.droppedFrames = Int64(max(event.numberOfDroppedVideoFrames, 0))
      if event.indicatedBitrate > 0, info.videoBitrateKbps == 0 { info.videoBitrateKbps = (event.indicatedBitrate / 1000).rounded() }
    }
    return info
  }

  /// The asset's formats as plain names (track format descriptions, frame rate, data rates).
  private static func mediaInfo(asset: AVURLAsset, url: URL, video: AVAssetTrack?, audio: AVAssetTrack?) -> AvMediaInfoMsg {
    let videoFormat = (video?.formatDescriptions.first).map { $0 as! CMFormatDescription }
    let audioFormat = (audio?.formatDescriptions.first).map { $0 as! CMAudioFormatDescription }
    func ext(_ key: CFString) -> String? {
      videoFormat.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String }
    }
    let asbd = audioFormat.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
    let depth = videoFormat.flatMap {
      CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int
    }
    let transfer = NativeMediaNames.transfer(cv: ext(kCMFormatDescriptionExtension_TransferFunction))
    let hdr = transfer == "PQ (HDR10)" || transfer == "HLG"
    let fileType = url.pathExtension.lowercased()
    let container = AvCanPlayProbe.isHls(url) ? "HLS"
      : (["mov", "qt"].contains(fileType) ? "QuickTime" : fileType.isEmpty ? nil : fileType.uppercased())
    return AvMediaInfoMsg(
      container: container,
      videoCodec: videoFormat.map { NativeMediaNames.codec(fourCC: CMFormatDescriptionGetMediaSubType($0)) },
      audioCodec: audioFormat.map { NativeMediaNames.codec(fourCC: CMFormatDescriptionGetMediaSubType($0)) },
      audioChannels: asbd.flatMap { NativeMediaNames.channels(Int($0.mChannelsPerFrame)) },
      audioSampleRate: asbd.flatMap { $0.mSampleRate > 0 ? Int64($0.mSampleRate) : nil },
      colorSpace: NativeMediaNames.matrix(cv: ext(kCMFormatDescriptionExtension_YCbCrMatrix)),
      primaries: NativeMediaNames.primaries(cv: ext(kCMFormatDescriptionExtension_ColorPrimaries)),
      transfer: transfer ?? (videoFormat == nil ? nil : "SDR"),
      bitDepth: videoFormat == nil ? nil : depth.map { "\($0)-bit" } ?? (hdr ? "10-bit" : "8-bit"),
      decoder: videoFormat == nil ? nil : "Hardware (AVPlayer)",
      fps: Double(video?.nominalFrameRate ?? 0),
      videoBitrateKbps: Double(video?.estimatedDataRate ?? 0) / 1000,
      audioBitrateKbps: Double(audio?.estimatedDataRate ?? 0) / 1000,
      droppedFrames: 0
    )
  }

  static func time(_ ms: Int64) -> CMTime {
    CMTime(value: ms, timescale: 1000)
  }

  // MARK: - Dispose

  /// Stops everything and lets go of the player (no state after this).
  func dispose() {
    guard !disposed else { return }
    finishPipRestore(false)
    resumeAfterPipRestore = false
    cast?.cancel()
    cast = nil
    native?.dispose()
    native = nil
    wantsPlay = false
    player.pause()
    resetItem()
    disposed = true
    if pipActive || pipStarting { pipController?.stopPictureInPicture() }
    dropPipController()
    surface?.hideAvLayer(playerLayer)
    playerLayer.player = nil
    surface = nil
    for o in playerObservations { o.invalidate() }
    playerObservations = []
    for t in appTokens { NotificationCenter.default.removeObserver(t) }
    appTokens = []
  }
}

// MARK: - AVPictureInPictureControllerDelegate

extension AvPlayerSession: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = true
    updateCaptionOutput()
    pushNow()
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = false
    pipActive = true
    pushNow()
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  failedToStartPictureInPictureWithError error: Error) {
    pipStarting = false
    pipActive = false
    updateCaptionOutput()
    pushNow()
    // Another app may have held PiP: claim the session and try again, twice at most.
    guard pipStartRetries < 2 else { pipStartRetries = 0; return }
    pipStartRetries += 1
    let gen = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, !self.disposed, gen == self.generation else { return }
      NativeAudioSessionGate.activate()
      self.startPip()
    }
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    pipStarting = false
    pipActive = false
    updateCaptionOutput()
    let wasRestoring = restoringFromPip
    restoringFromPip = false
    if surface == nil {
      playerLayer.removeFromSuperlayer()
      dropPipController()
      if !wasRestoring {
        resumeAfterPipRestore = false
        pause()
      }
    } else {
      if wasRestoring && resumeAfterPipRestore && player.rate == 0 && !ended {
        startPlayback()
      }
      resumeAfterPipRestore = false
      if pipController == nil { makePipController() }
    }
    pushNow()
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    restoringFromPip = true
    resumeAfterPipRestore = (player.rate != 0) || wantsPlay
    if surface?.window != nil {
      completionHandler(true)
      return
    }
    finishPipRestore(false)
    pipRestoreCompletion = completionHandler
    sink?.restorePip(playerId: playerId) { [weak self] in
      self?.finishPipRestore(false)
    }
  }
}

// MARK: - AVPlayerItemLegibleOutputPushDelegate

extension AvPlayerSession: AVPlayerItemLegibleOutputPushDelegate {
  /// The cues showing from [itemTime] on (none: the last one ended).
  func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                     nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
    nativeOnMain { [weak self, weak output] in
      guard let self, let output, output === self.captionOutput else { return }
      self.showCaptions(strings)
    }
  }
}

/// A decoded frame handed to the encoding queue once (nothing else touches it meanwhile).
private struct AvFrame: @unchecked Sendable {
  let pixels: CVPixelBuffer
}
