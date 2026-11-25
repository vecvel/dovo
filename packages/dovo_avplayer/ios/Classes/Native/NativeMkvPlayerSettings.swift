// The native engine's user settings that libmpv used to apply on iOS: audio processing (equalizer,
// night mode, loudness, downmix, volume boost), picture adjustments, forced deinterlacing and the
// text-subtitle style. Each setting is kept here and applied by the stage that owns it.

import Foundation

extension NativeMkvPlayer {
  func setAudioFilter(_ filter: AvAudioFilterMsg) {
    settings.audioFilter = filter
    applyAudioSettings()
  }

  /// Picture adjustments apply where the engine decodes the pictures itself (its software decoders
  /// and interlaced video); pictures the display layer decodes in hardware show unadjusted until the
  /// hardware path decodes to pictures too (docs/v1.2/player/ENGINE_TODO.md).
  func setVideoAdjust(_ adjust: AvVideoAdjustMsg) {
    settings.videoAdjust = adjust
    applyVideoAdjust()
  }


  @MainActor
  func setSubtitleStyle(_ style: AvSubtitleStyleMsg) {
    settings.subtitleStyle = style
    applySubtitleStyle()
  }

  func setDeinterlace(_ on: Bool) {
    settings.forceDeinterlace = on
    applyDeinterlace()
  }
}

/// The settings a native player applies (main thread writes, stages read).
final class NativePlayerSettings {
  var audioFilter: AvAudioFilterMsg?
  /// 0–3 (1 = 100 %); above 1 the processor boosts.
  var volume: Double = 1
  var videoAdjust: AvVideoAdjustMsg?
  var forceDeinterlace = false
  var audioDelayMs: Int64 = 0
  var subtitleDelayMs: Int64 = 0
  var subtitleStyle: AvSubtitleStyleMsg?
}
