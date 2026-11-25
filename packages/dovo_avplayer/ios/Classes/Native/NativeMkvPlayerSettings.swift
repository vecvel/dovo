// The native engine's user settings that libmpv used to apply on iOS: audio processing (equalizer,
// night mode, loudness, downmix, volume boost), picture adjustments, forced deinterlacing and the
// text-subtitle style. Each setting is kept here and applied by the stage that owns it.

import Foundation

extension NativeMkvPlayer {
  func setAudioFilter(_ filter: AvAudioFilterMsg) { settings.audioFilter = filter }

  func setVideoAdjust(_ adjust: AvVideoAdjustMsg) { settings.videoAdjust = adjust }

  func setDeinterlace(_ on: Bool) { settings.forceDeinterlace = on }

  @MainActor
  func setSubtitleStyle(_ style: AvSubtitleStyleMsg) { settings.subtitleStyle = style }
}

/// The settings a native player applies (main thread writes, stages read).
final class NativePlayerSettings {
  var audioFilter: AvAudioFilterMsg?
  var videoAdjust: AvVideoAdjustMsg?
  var forceDeinterlace = false
  var subtitleStyle: AvSubtitleStyleMsg?
}
