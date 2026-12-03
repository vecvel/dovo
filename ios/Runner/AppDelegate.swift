import AVFoundation
import AVKit
import Flutter
import MediaPlayer
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let deviceOrientationHandler = DeviceOrientationStreamHandler()
  private static var pendingMedia: String?
  private static var mediaChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    DownloadLiveActivityBridge.shared.startObserving()
    if let url = launchOptions?[.url] as? URL {
      AppDelegate.handleIncomingUrl(url)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    AppDelegate.handleIncomingUrl(url)
    return super.application(app, open: url, options: options)
  }

  private static var lastIncoming: (url: URL, at: Date)?

  static func handleIncomingUrl(_ url: URL) {
    // The scene and the app delegate can both report the same open; Dart sees it once.
    if let last = lastIncoming, last.url == url, Date().timeIntervalSince(last.at) < 2 { return }
    lastIncoming = (url, Date())
    let mediaString: String
    if url.isFileURL {
      _ = url.startAccessingSecurityScopedResource()
      mediaString = url.path
    } else {
      mediaString = url.absoluteString
    }
    pendingMedia = mediaString
    mediaChannel?.invokeMethod("onOpenMedia", arguments: mediaString)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DovoDeviceOrientation") {
      FlutterEventChannel(name: "dovo/device_orientation", binaryMessenger: registrar.messenger())
        .setStreamHandler(deviceOrientationHandler)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DovoMediaIntent") {
      let channel = FlutterMethodChannel(name: "dovo/media_intent", binaryMessenger: registrar.messenger())
      AppDelegate.mediaChannel = channel
      channel.setMethodCallHandler { (call, result) in
        if call.method == "getInitialMedia" {
          let media = AppDelegate.pendingMedia
          AppDelegate.pendingMedia = nil
          result(media)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      if let pending = AppDelegate.pendingMedia {
        channel.invokeMethod("onOpenMedia", arguments: pending)
      }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DovoPlayerSystem") {
      PlayerSystemBridge.shared.attach(messenger: registrar.messenger())
      registrar.register(AirPlayRoutePickerFactory(), withId: "dovo/airplay_route_picker")
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DovoVideoMerge") {
      VideoMergeBridge.attach(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DovoSpeakerCare") {
      SpeakerCareBridge.shared.attach(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DovoShareStatus") {
      ShareStatusBridge.shared.attach(messenger: registrar.messenger())
    }
  }
}

/// The player's link to the phone (`dovo/player_system`): the screen brightness for the
/// left-side swipe, the playback audio session (sound with the silent switch on and, when the user
/// turns it on, in the background) and the lock-screen / Control Center Now Playing card, whose
/// buttons come back to Dart as `remoteCommand` calls.
final class PlayerSystemBridge: NSObject {
  static let shared = PlayerSystemBridge()

  private var channel: FlutterMethodChannel?
  private var commandTargets: [(MPRemoteCommand, Any)] = []
  private var volumeView: MPVolumeView?
  private var volumeObservation: NSKeyValueObservation?

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dovo/player_system", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    self.channel = channel
  }

  private var activeWindow: UIWindow? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
  }

  private var screen: UIScreen {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen ?? UIScreen.main
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "getBrightness":
      result(Double(screen.brightness))
    case "setBrightness":
      if let value = args["value"] as? Double {
        screen.brightness = CGFloat(min(max(value, 0), 1))
      }
      result(nil)
    case "getSystemVolume":
      result(Double(AVAudioSession.sharedInstance().outputVolume))
    case "setSystemVolume":
      if let value = args["value"] as? Double {
        setSystemVolume(value)
      }
      result(nil)
    case "activate":
      activate()
      result(nil)
    case "deactivate":
      deactivate()
      result(nil)
    case "setNowPlaying":
      setNowPlaying(args)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func ensureVolumeView() -> MPVolumeView {
    if let existing = volumeView {
      if existing.superview == nil, let window = activeWindow {
        window.addSubview(existing)
        existing.layoutIfNeeded()
      }
      return existing
    }
    let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
    view.alpha = 0.01
    view.isUserInteractionEnabled = false
    view.isHidden = false
    if let window = activeWindow {
      window.addSubview(view)
      view.layoutIfNeeded()
    }
    volumeView = view
    return view
  }

  private func installSystemVolumeBridge() {
    _ = ensureVolumeView()
    if volumeObservation == nil {
      let session = AVAudioSession.sharedInstance()
      volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
        guard let value = change.newValue else { return }
        DispatchQueue.main.async {
          self?.channel?.invokeMethod("systemVolumeChanged", arguments: ["value": Double(value)])
        }
      }
    }
  }

  private func uninstallSystemVolumeBridge() {
    volumeObservation?.invalidate()
    volumeObservation = nil
    volumeView?.removeFromSuperview()
    volumeView = nil
  }

  private func setSystemVolume(_ value: Double) {
    let clamped = Float(min(max(value, 0), 1))
    // A volume view that was only just put in the window may not have its slider yet (Speaker Care
    // sets the volume before the player ever opened), so a fresh one gets the value again shortly.
    let fresh = volumeView?.superview == nil
    apply(clamped, to: ensureVolumeView())
    if fresh {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
        guard let self, let view = self.volumeView else { return }
        self.apply(clamped, to: view)
      }
    }
  }

  private func apply(_ volume: Float, to view: MPVolumeView) {
    if let slider = view.subviews.first(where: { $0 is UISlider }) as? UISlider {
      slider.setValue(volume, animated: false)
      slider.sendActions(for: .valueChanged)
    }
  }

  private func activate() {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
    } catch {
      // Playback still works on the previous category; the silent switch then mutes it.
    }
    installSystemVolumeBridge()
    registerCommands()
  }

  private func deactivate() {
    uninstallSystemVolumeBridge()
    unregisterCommands()
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    cachedArtwork = nil
    do {
      try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    } catch {
      // Another part of the app (the editor) may still hold the session.
    }
  }

  private func registerCommands() {
    if !commandTargets.isEmpty { return }
    let center = MPRemoteCommandCenter.shared()
    func add(_ command: MPRemoteCommand, _ handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
      command.isEnabled = true
      commandTargets.append((command, command.addTarget(handler: handler)))
    }
    add(center.playCommand) { [weak self] _ in self?.send("play") ?? .commandFailed }
    add(center.pauseCommand) { [weak self] _ in self?.send("pause") ?? .commandFailed }
    add(center.togglePlayPauseCommand) { [weak self] _ in self?.send("toggle") ?? .commandFailed }
    add(center.nextTrackCommand) { [weak self] _ in self?.send("next") ?? .commandFailed }
    add(center.previousTrackCommand) { [weak self] _ in self?.send("previous") ?? .commandFailed }
    add(center.changePlaybackPositionCommand) { [weak self] event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      return self?.send("seek", positionMs: Int(event.positionTime * 1000)) ?? .commandFailed
    }
    center.skipForwardCommand.preferredIntervals = [15]
    center.skipBackwardCommand.preferredIntervals = [15]
    add(center.skipForwardCommand) { [weak self] _ in self?.send("skip", positionMs: 15000) ?? .commandFailed }
    add(center.skipBackwardCommand) { [weak self] _ in self?.send("skip", positionMs: -15000) ?? .commandFailed }
  }

  private func unregisterCommands() {
    for (command, target) in commandTargets {
      command.removeTarget(target)
      command.isEnabled = false
    }
    commandTargets.removeAll()
  }

  private func send(_ command: String, positionMs: Int? = nil) -> MPRemoteCommandHandlerStatus {
    guard let channel = channel else { return .commandFailed }
    var args: [String: Any] = ["command": command]
    if let positionMs = positionMs { args["positionMs"] = positionMs }
    channel.invokeMethod("remoteCommand", arguments: args)
    return .success
  }

  /// The last video picture sent, by its file and that file's modification time (a resume frame
  /// is rewritten in place), so position updates never decode it again.
  private var cachedArtwork: (key: String, artwork: MPMediaItemArtwork)?
  private lazy var logoArtwork: MPMediaItemArtwork? = UIImage(named: "NowPlayingLogo").map(Self.artwork)

  /// The card's picture: the image at [path] when it is a readable image, else the Dovo logo.
  /// Paths are never logged (rule 30).
  private func artwork(at path: String?) -> MPMediaItemArtwork? {
    guard let path, path.hasPrefix("/"),
          let attributes = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = attributes[.modificationDate] as? Date else { return logoArtwork }
    let key = "\(path)|\(modified.timeIntervalSince1970)"
    if let cached = cachedArtwork, cached.key == key { return cached.artwork }
    guard let image = UIImage(contentsOfFile: path) else { return logoArtwork }
    let artwork = Self.artwork(image)
    cachedArtwork = (key, artwork)
    return artwork
  }

  private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
    MPMediaItemArtwork(boundsSize: image.size) { _ in image }
  }

  private func setNowPlaying(_ args: [String: Any]) {
    let durationMs = (args["durationMs"] as? NSNumber)?.doubleValue ?? 0
    let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0
    let rate = (args["rate"] as? NSNumber)?.doubleValue ?? 0
    let hasNext = args["hasNext"] as? Bool ?? false
    let hasPrevious = args["hasPrevious"] as? Bool ?? false
    let center = MPRemoteCommandCenter.shared()
    // A queue shows next/previous; a single video shows 15-second skips instead.
    center.nextTrackCommand.isEnabled = hasNext
    center.previousTrackCommand.isEnabled = hasPrevious
    center.skipForwardCommand.isEnabled = !hasNext
    center.skipBackwardCommand.isEnabled = !hasPrevious
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: args["title"] as? String ?? "",
      MPMediaItemPropertyPlaybackDuration: durationMs / 1000,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: positionMs / 1000,
      MPNowPlayingInfoPropertyPlaybackRate: rate,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
    ]
    if rate > 0 { info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = rate }
    if let artwork = artwork(at: args["artworkPath"] as? String) {
      info[MPMediaItemPropertyArtwork] = artwork
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
  }
}

/// The system AirPlay button (AVRoutePickerView) for the player's top bar.
final class AirPlayRoutePickerFactory: NSObject, FlutterPlatformViewFactory {
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    AirPlayRoutePickerView(frame: frame, arguments: args as? [String: Any] ?? [:])
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class AirPlayRoutePickerView: NSObject, FlutterPlatformView {
  private let picker: AVRoutePickerView

  init(frame: CGRect, arguments: [String: Any]) {
    picker = AVRoutePickerView(frame: frame)
    super.init()
    picker.backgroundColor = .clear
    picker.prioritizesVideoDevices = true
    picker.tintColor = AirPlayRoutePickerView.color(arguments["tint"]) ?? .white
    picker.activeTintColor = AirPlayRoutePickerView.color(arguments["activeTint"]) ?? .systemRed
  }

  func view() -> UIView { picker }

  private static func color(_ value: Any?) -> UIColor? {
    guard let argb = (value as? NSNumber)?.uint32Value else { return nil }
    return UIColor(
      red: CGFloat((argb >> 16) & 0xFF) / 255,
      green: CGFloat((argb >> 8) & 0xFF) / 255,
      blue: CGFloat(argb & 0xFF) / 255,
      alpha: CGFloat((argb >> 24) & 0xFF) / 255
    )
  }
}

/// Streams how the phone is physically held, as the matching interface orientation
/// ("portraitUp", "portraitDown", "landscapeLeft", "landscapeRight"). UIKit stops reporting
/// changes while the user's rotation lock is on, so the player honours it.
final class DeviceOrientationStreamHandler: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?
  private var observer: NSObjectProtocol?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    observer = NotificationCenter.default.addObserver(
      forName: UIDevice.orientationDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.emit()
    }
    emit()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    if let observer = observer {
      NotificationCenter.default.removeObserver(observer)
      UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }
    observer = nil
    sink = nil
    return nil
  }

  private func emit() {
    // Device and interface landscape are mirrored: a phone turned to its left shows the
    // interface's right side up.
    let name: String?
    switch UIDevice.current.orientation {
    case .portrait: name = "portraitUp"
    case .portraitUpsideDown: name = "portraitDown"
    case .landscapeLeft: name = "landscapeRight"
    case .landscapeRight: name = "landscapeLeft"
    default: name = nil  // Face up/down or unknown: keep the last orientation.
    }
    if let name = name {
      sink?(name)
    }
  }
}

/// Concatenates compatible video clips into one MP4 using AVFoundation
/// passthrough composition (falling back to re-encoding only when tracks differ).
private enum VideoMergeBridge {
  private static let lock = NSLock()
  private static var cancelled = false
  private static var activeSession: AVAssetExportSession?

  private static func isCancelled() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  static func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dovo/video_merge", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      if call.method == "cancelMerge" {
        lock.lock()
        cancelled = true
        let session = activeSession
        lock.unlock()
        session?.cancelExport()
        result(nil)
        return
      }
      guard call.method == "mergeVideos",
            let args = call.arguments as? [String: Any],
            let inputs = args["inputs"] as? [String],
            let outputPath = args["outputPath"] as? String,
            inputs.count >= 2 else {
        result(FlutterError(code: "INVALID_ARGS", message: "Expected >= 2 video inputs", details: nil))
        return
      }
      lock.lock()
      cancelled = false
      lock.unlock()
      DispatchQueue.global(qos: .userInitiated).async {
        merge(inputs: inputs, outputPath: outputPath) { success, isCancel, error in
          DispatchQueue.main.async {
            if isCancel {
              result(FlutterError(code: "MERGE_CANCELLED", message: "Cancelled", details: nil))
            } else if let error = error {
              result(FlutterError(code: "MERGE_FAILED", message: error, details: nil))
            } else {
              result(success)
            }
          }
        }
      }
    }
  }

  private static func merge(
    inputs: [String],
    outputPath: String,
    completion: @escaping (Bool, Bool, String?) -> Void
  ) {
    let composition = AVMutableComposition()
    guard let videoTrack = composition.addMutableTrack(
      withMediaType: .video,
      preferredTrackID: kCMPersistentTrackID_Invalid
    ) else {
      completion(false, false, "Unable to allocate video track")
      return
    }
    var audioTrack: AVMutableCompositionTrack?
    var cursor = CMTime.zero
    var firstPreferredTransform: CGAffineTransform?

    for path in inputs {
      if isCancelled() {
        completion(false, true, nil)
        return
      }
      let url = path.contains("://") ? (URL(string: path) ?? URL(fileURLWithPath: path)) : URL(fileURLWithPath: path)
      let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
      let duration = asset.duration
      guard duration.isValid, CMTimeCompare(duration, .zero) > 0 else {
        if isCancelled() {
          completion(false, true, nil)
        } else {
          completion(false, false, "Invalid duration for \(url.lastPathComponent)")
        }
        return
      }
      let timeRange = CMTimeRange(start: .zero, duration: duration)
      guard let srcVideo = asset.tracks(withMediaType: .video).first else {
        completion(false, false, "No video track in \(url.lastPathComponent)")
        return
      }
      if firstPreferredTransform == nil {
        firstPreferredTransform = srcVideo.preferredTransform
      }
      do {
        try videoTrack.insertTimeRange(timeRange, of: srcVideo, at: cursor)
        if let srcAudio = asset.tracks(withMediaType: .audio).first {
          if audioTrack == nil {
            audioTrack = composition.addMutableTrack(
              withMediaType: .audio,
              preferredTrackID: kCMPersistentTrackID_Invalid
            )
          }
          try audioTrack?.insertTimeRange(timeRange, of: srcAudio, at: cursor)
        }
      } catch {
        completion(false, isCancelled(), error.localizedDescription)
        return
      }
      cursor = CMTimeAdd(cursor, duration)
    }

    if isCancelled() {
      completion(false, true, nil)
      return
    }

    if let t = firstPreferredTransform {
      videoTrack.preferredTransform = t
    }

    let outputUrl = URL(fileURLWithPath: outputPath)
    try? FileManager.default.removeItem(at: outputUrl)

    func runExport(preset: String, allowFallback: Bool) {
      if isCancelled() {
        try? FileManager.default.removeItem(at: outputUrl)
        completion(false, true, nil)
        return
      }
      guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
        completion(false, false, "Cannot create AVAssetExportSession")
        return
      }
      lock.lock()
      activeSession = session
      let cancelledNow = cancelled
      lock.unlock()
      if cancelledNow {
        session.cancelExport()
        try? FileManager.default.removeItem(at: outputUrl)
        lock.lock()
        activeSession = nil
        lock.unlock()
        completion(false, true, nil)
        return
      }
      session.outputURL = outputUrl
      session.outputFileType = .mp4
      session.shouldOptimizeForNetworkUse = true
      session.exportAsynchronously {
        lock.lock()
        activeSession = nil
        let didCancel = cancelled || session.status == .cancelled
        lock.unlock()
        if didCancel {
          try? FileManager.default.removeItem(at: outputUrl)
          completion(false, true, nil)
        } else if session.status == .completed {
          completion(true, false, nil)
        } else if allowFallback {
          try? FileManager.default.removeItem(at: outputUrl)
          runExport(preset: AVAssetExportPresetHighestQuality, allowFallback: false)
        } else {
          try? FileManager.default.removeItem(at: outputUrl)
          completion(false, false, session.error?.localizedDescription ?? "Export failed")
        }
      }
    }

    runExport(preset: AVAssetExportPresetPassthrough, allowFallback: true)
  }
}
