// The native engine's user settings that libmpv used to apply on iOS: audio processing (equalizer,
// night mode, loudness, downmix, volume boost), picture adjustments, forced deinterlacing and the
// text-subtitle style. Plain values owned by the engine (the session converts the bridge's
// messages), so every engine file builds without the Flutter bridge.

import Foundation

/// Audio processing after decoding.
struct NativeAudioFilter: Equatable {
  var bandFrequencies: [Int] = []
  var bandGainsDb: [Double] = []
  var nightMode = false
  var loudnessNormalization = false
  /// `auto`, `stereo`, `mono` or `5.1`.
  var downmix = "auto"
}

/// Picture adjustments, each -100…100 with 0 neutral.
struct NativeVideoAdjust: Equatable {
  var brightness = 0.0
  var contrast = 0.0
  var saturation = 0.0
  var gamma = 0.0
  var hue = 0.0
}

/// How text subtitles are drawn (colours ARGB).
struct NativeSubtitleStyle: Equatable {
  var fontFamily = ""
  var fontSize = 55.0
  var fontColor: Int64 = 0xFFFF_FFFF
  var borderColor: Int64 = 0xFF00_0000
  var borderSize = 3.0
  var backgroundColor: Int64 = 0
  var shadowOffset = 1.5
  /// 0–100, 100 = bottom.
  var verticalPosition: Int64 = 100
  var scale = 1.0
  var overrideAss = true
}

/// The settings a native player applies; the session keeps one across files (main thread writes,
/// stages read).
final class NativePlayerSettings {
  var audioFilter: NativeAudioFilter?
  /// 0–3 (1 = 100 %); above 1 the processor boosts.
  var volume: Double = 1
  var videoAdjust: NativeVideoAdjust?
  var forceDeinterlace = false
  var audioDelayMs: Int64 = 0
  var subtitleDelayMs: Int64 = 0
  var subtitleStyle: NativeSubtitleStyle?
}
