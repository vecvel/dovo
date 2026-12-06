// The native player's own vocabulary: what it is asked to open, what it reports (state, tracks,
// media facts, chapters, the can-play answer), the surface it draws on and the two platform helpers
// it needs. The engine owns these plain values; a host (the Flutter plugin) converts its messages
// to and from them, so the player builds without any bridge.

import AVFoundation
import UIKit

/// Whether the engine can play a file, and why not.
public struct NativePlayerCanPlay: Hashable {
  public var playable: Bool
  public var hasVideo: Bool
  public var hasAudio: Bool
  public var reason: String?

  public init(playable: Bool, hasVideo: Bool, hasAudio: Bool, reason: String? = nil) {
    self.playable = playable
    self.hasVideo = hasVideo
    self.hasAudio = hasAudio
    self.reason = reason
  }
}

/// One selectable track (`kind`: video, audio or subtitle).
public struct NativePlayerTrack: Hashable {
  public var id: String
  public var kind: String
  public var selected: Bool
  public var title: String?
  public var language: String?
  public var languageName: String?
  public var channelLayout: String?
  public var isForced: Bool?
  public var characteristics: [String]?

  public init(
    id: String,
    kind: String,
    selected: Bool,
    title: String? = nil,
    language: String? = nil,
    languageName: String? = nil,
    channelLayout: String? = nil,
    isForced: Bool? = nil,
    characteristics: [String]? = nil
  ) {
    self.id = id
    self.kind = kind
    self.selected = selected
    self.title = title
    self.language = language
    self.languageName = languageName
    self.channelLayout = channelLayout
    self.isForced = isForced
    self.characteristics = characteristics
  }
}

/// The playing file's facts for the statistics view.
public struct NativePlayerMediaInfo: Hashable {
  public var container: String?
  public var videoCodec: String?
  public var audioCodec: String?
  public var audioChannels: String?
  public var audioSampleRate: Int64?
  public var colorSpace: String?
  public var primaries: String?
  public var transfer: String?
  public var bitDepth: String?
  public var decoder: String?
  public var fps: Double
  public var videoBitrateKbps: Double
  public var audioBitrateKbps: Double
  public var droppedFrames: Int64

  public init(container: String? = nil, videoCodec: String? = nil, audioCodec: String? = nil, audioChannels: String? = nil,
              audioSampleRate: Int64? = nil, colorSpace: String? = nil, primaries: String? = nil, transfer: String? = nil,
              bitDepth: String? = nil, decoder: String? = nil, fps: Double, videoBitrateKbps: Double,
              audioBitrateKbps: Double, droppedFrames: Int64) {
    self.container = container
    self.videoCodec = videoCodec
    self.audioCodec = audioCodec
    self.audioChannels = audioChannels
    self.audioSampleRate = audioSampleRate
    self.colorSpace = colorSpace
    self.primaries = primaries
    self.transfer = transfer
    self.bitDepth = bitDepth
    self.decoder = decoder
    self.fps = fps
    self.videoBitrateKbps = videoBitrateKbps
    self.audioBitrateKbps = audioBitrateKbps
    self.droppedFrames = droppedFrames
  }
}

/// A chapter mark.
public struct NativePlayerChapter: Hashable {
  public var startMs: Int64
  public var title: String?

  public init(startMs: Int64, title: String? = nil) {
    self.startMs = startMs
    self.title = title
  }
}

/// Everything the player reports at once.
public struct NativePlayerState: Hashable {
  public var playerId: Int64
  public var status: String
  public var positionMs: Int64
  public var durationMs: Int64
  public var bufferedMs: Int64
  public var rate: Double
  public var volume: Double
  public var muted: Bool
  public var width: Int64
  public var height: Int64
  public var isLive: Bool
  public var pipPossible: Bool
  public var pipActive: Bool
  public var externalPlaybackActive: Bool
  public var externalRouteName: String?
  public var tracks: [NativePlayerTrack]
  public var errorCode: String?
  public var errorMessage: String?
  public var info: NativePlayerMediaInfo?
  public var chapters: [NativePlayerChapter]?

  public init(playerId: Int64, status: String, positionMs: Int64, durationMs: Int64, bufferedMs: Int64, rate: Double,
              volume: Double, muted: Bool, width: Int64, height: Int64, isLive: Bool, pipPossible: Bool, pipActive: Bool,
              externalPlaybackActive: Bool, externalRouteName: String? = nil, tracks: [NativePlayerTrack],
              errorCode: String? = nil, errorMessage: String? = nil, info: NativePlayerMediaInfo? = nil,
              chapters: [NativePlayerChapter]? = nil) {
    self.playerId = playerId
    self.status = status
    self.positionMs = positionMs
    self.durationMs = durationMs
    self.bufferedMs = bufferedMs
    self.rate = rate
    self.volume = volume
    self.muted = muted
    self.width = width
    self.height = height
    self.isLive = isLive
    self.pipPossible = pipPossible
    self.pipActive = pipActive
    self.externalPlaybackActive = externalPlaybackActive
    self.externalRouteName = externalRouteName
    self.tracks = tracks
    self.errorCode = errorCode
    self.errorMessage = errorMessage
    self.info = info
    self.chapters = chapters
  }
}

/// How a file starts playing.
public struct NativePlayerOpenRequest: Hashable {
  public var autoplay: Bool
  public var volume: Double
  public var muted: Bool
  public var rate: Double
  public var startMs: Int64?

  public init(autoplay: Bool, volume: Double, muted: Bool, rate: Double, startMs: Int64? = nil) {
    self.autoplay = autoplay
    self.volume = volume
    self.muted = muted
    self.rate = rate
    self.startMs = startMs
  }
}

/// The view the player draws its picture layer and subtitles into.
public protocol NativeVideoSurface: AnyObject {
  /// The picture's size (where the picture, and so the subtitles, sit).
  var nativePictureSize: CGSize { get set }
  var nativeGravity: AVLayerVideoGravity { get set }
  /// The size subtitle pictures are drawn at.
  var nativeSubtitlePixelSize: CGSize { get }
  func showNative(_ layer: CALayer)
  func hideNative(_ layer: CALayer)
  func setNativeSubtitle(_ image: CGImage?, force: Bool)
  func setNativeSecondarySubtitle(_ image: CGImage?, force: Bool)
}

/// The playback audio session (Picture in Picture and background playback need it).
public enum NativeAudioSessionGate {
  /// Category `.playback`, mode `.moviePlayback`, active. Never deactivated here on pause.
  public static func activate() {
    configure()
    try? AVAudioSession.sharedInstance().setActive(true)
  }

  /// Asks the output for the audio's own sample rate, so an output that runs at it (a USB DAC, an
  /// AirPlay or Bluetooth receiver that can) plays the samples without iOS resampling them. Outputs
  /// with one fixed rate (the built-in speaker and headphone adapter, 48 kHz) keep theirs.
  public static func preferSampleRate(_ rate: Double) {
    guard rate > 0 else { return }
    let session = AVAudioSession.sharedInstance()
    if session.preferredSampleRate != rate {
      try? session.setPreferredSampleRate(rate)
    }
  }

  /// Category `.playback`, mode `.moviePlayback`, without activating (no other app is cut off).
  public static func configure() {
    let session = AVAudioSession.sharedInstance()
    if session.category != .playback || session.mode != .moviePlayback {
      try? session.setCategory(.playback, mode: .moviePlayback, options: [])
    }
  }
}

/// Runs [body] on the main thread: now when already there, else on the next main-queue turn.
public func nativeOnMain(_ body: @escaping () -> Void) {
  if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
}

/// [time] in whole milliseconds (0 when not a positive finite time).
public func nativeMs(_ time: CMTime) -> Int64 {
  guard time.isNumeric else { return 0 }
  let seconds = time.seconds
  guard seconds.isFinite, seconds > 0 else { return 0 }
  return Int64((seconds * 1000).rounded())
}

public extension NativeVideoSurface {
  func setNativeSubtitle(_ image: CGImage?) { setNativeSubtitle(image, force: false) }
  func setNativeSecondarySubtitle(_ image: CGImage?) { setNativeSecondarySubtitle(image, force: false) }
}
