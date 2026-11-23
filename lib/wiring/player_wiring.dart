// OWNER: HYB-03
//
// The player's engine (docs/v1.2/player/HYBRID_PLAYER.md): on iOS the hybrid engine, which plays
// what iOS plays itself on AVPlayer (Picture in Picture, AirPlay of the video, hardware decoding)
// and everything else on libmpv; on every other platform libmpv alone, as before.
//
// Nothing here logs (ARCH v1.2 rule 30).

import 'package:dovo_engine/dovo_engine.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoFonts;
import 'package:flutter/foundation.dart';

/// The engine the app plays with on [platform] (default: this device). [createMpv] builds the
/// libmpv engine (default: with the app's subtitle fonts); the hybrid engine creates it the first
/// time a file needs it.
PlaybackEngine createPlaybackEngine({TargetPlatform? platform, PlaybackEngine Function()? createMpv}) {
  final mpv = createMpv ?? () => MpvPlaybackEngine(subtitleFontAssets: DovoFonts.files);
  final target = platform ?? defaultTargetPlatform;
  if (!kIsWeb && target == TargetPlatform.iOS) return HybridPlaybackEngine(createMpv: mpv);
  return mpv();
}
