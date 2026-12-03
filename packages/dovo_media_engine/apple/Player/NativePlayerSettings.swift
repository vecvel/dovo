// The native engine's user settings that libmpv used to apply on iOS: audio processing (equalizer,
// night mode, loudness, downmix, volume boost), picture adjustments, forced deinterlacing and the
// text-subtitle style. Plain values owned by the engine (the session converts the bridge's
// messages), so every engine file builds without the Flutter bridge.

import Foundation

/// Audio processing after decoding.
public struct NativeAudioFilter: Equatable {
  public var bandFrequencies: [Int] = []
  public var bandGainsDb: [Double] = []
  public var nightMode = false
  public var loudnessNormalization = false
  /// `auto`, `stereo`, `mono` or `5.1`.
  public var downmix = "auto"

  public init(bandFrequencies: [Int] = [], bandGainsDb: [Double] = [], nightMode: Bool = false,
              loudnessNormalization: Bool = false, downmix: String = "auto") {
    self.bandFrequencies = bandFrequencies
    self.bandGainsDb = bandGainsDb
    self.nightMode = nightMode
    self.loudnessNormalization = loudnessNormalization
    self.downmix = downmix
  }
}

/// Picture adjustments, each -100…100 with 0 neutral.
public struct NativeVideoAdjust: Equatable {
  public var brightness = 0.0
  public var contrast = 0.0
  public var saturation = 0.0
  public var gamma = 0.0
  public var hue = 0.0

  public init(brightness: Double = 0, contrast: Double = 0, saturation: Double = 0, gamma: Double = 0, hue: Double = 0) {
    self.brightness = brightness
    self.contrast = contrast
    self.saturation = saturation
    self.gamma = gamma
    self.hue = hue
  }
}

/// How text subtitles are drawn (colours ARGB).
public struct NativeSubtitleStyle: Equatable {
  public var fontFamily = ""
  public var fontSize = 55.0
  public var fontColor: Int64 = 0xFFFF_FFFF
  public var borderColor: Int64 = 0xFF00_0000
  public var borderSize = 3.0
  public var backgroundColor: Int64 = 0
  public var shadowOffset = 1.5
  /// 0–100, 100 = bottom.
  public var verticalPosition: Int64 = 100
  public var scale = 1.0
  public var overrideAss = true

  public init(fontFamily: String = "", fontSize: Double = 55, fontColor: Int64 = 0xFFFF_FFFF,
              borderColor: Int64 = 0xFF00_0000, borderSize: Double = 3, backgroundColor: Int64 = 0,
              shadowOffset: Double = 1.5, verticalPosition: Int64 = 100, scale: Double = 1, overrideAss: Bool = true) {
    self.fontFamily = fontFamily
    self.fontSize = fontSize
    self.fontColor = fontColor
    self.borderColor = borderColor
    self.borderSize = borderSize
    self.backgroundColor = backgroundColor
    self.shadowOffset = shadowOffset
    self.verticalPosition = verticalPosition
    self.scale = scale
    self.overrideAss = overrideAss
  }
}

/// The settings a native player applies; the session keeps one across files (main thread writes,
/// stages read).
public final class NativePlayerSettings {
  public var audioFilter: NativeAudioFilter?
  /// 0–3 (1 = 100 %); above 1 the processor boosts.
  public var volume: Double = 1
  public var videoAdjust: NativeVideoAdjust?
  public var forceDeinterlace = false
  public var audioDelayMs: Int64 = 0
  public var subtitleDelayMs: Int64 = 0
  public var subtitleStyle: NativeSubtitleStyle?

  public init() {}
}
