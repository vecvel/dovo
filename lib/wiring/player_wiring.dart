// OWNER: HYB-03
//
// The player's engine (docs/v1.2/player/HYBRID_PLAYER.md): on iOS the hybrid engine, which plays
// what iOS plays itself on AVPlayer (Picture in Picture, AirPlay of the video, hardware decoding)
// and everything else, plus every setting AVPlayer can't apply, on Dovo's own native engine
// (docs/v1.2/player/NATIVE_ENGINE.md; libmpv is not in the iOS app). On every other platform
// libmpv alone, as before.
//
// Nothing here logs (ARCH v1.2 rule 30).

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
// The app root reads the package's flags file directly, like the other wiring files.
// ignore: implementation_imports
import 'package:dovo_features/flags.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoFonts;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

/// The engine the app plays with on [platform] (default: this device). [createMpv] builds the
/// libmpv engine for the other platforms (default: with the app's subtitle fonts); [createNative]
/// builds iOS's fallback engine (default: the native engine, forced). The hybrid engine creates its
/// fallback the first time a file needs it.
PlaybackEngine createPlaybackEngine({
  TargetPlatform? platform,
  PlaybackEngine Function()? createMpv,
  PlaybackEngine Function()? createNative,
}) {
  final target = platform ?? defaultTargetPlatform;
  if (!kIsWeb && target == TargetPlatform.iOS) {
    // libmpv is not in the iOS app: the native engine is the fallback whatever the flag says; the
    // flag still decides whether MKV and the other native containers skip AVPlayer's probe.
    final native = createNative ??
        () => AvPlayerEngine(host: PigeonAvPlayerHost.instance, nativeEngine: true, forceNative: true);
    return HybridPlaybackEngine(createMpv: native, nativeEngine: FeatureFlags.nativeEngineEnabled);
  }
  return (createMpv ?? () => MpvPlaybackEngine(subtitleFontAssets: DovoFonts.files))();
}

/// Player UI overrides for the active platform: on iOS AVPlayer + DovoMediaEngine play everything,
/// so no libmpv video widget renderer is needed.
List<Override> playerOverrides({TargetPlatform? platform}) {
  final target = platform ?? defaultTargetPlatform;
  if (!kIsWeb && target == TargetPlatform.iOS) return const [];
  return [
    playerMpvVideoRendererProvider.overrideWithValue(
      (context, controller, {required fit, required drawsColors, required engineDrawsSubtitles, required state}) =>
          MpvVideoOutput(
        key: const ValueKey('player-mpv-picture'),
        controller: controller,
        fit: fit,
        drawsColors: drawsColors,
        engineDrawsSubtitles: engineDrawsSubtitles,
        wrapPicture: ({required subtitles, required initialSubtitles, required videoRect, required child}) =>
            PlayerMpvPicture(
          adjust: drawsColors ? state.adjust : VideoAdjust.normal,
          drawsSubtitles: playerDrawsSubtitlesOverColors(
            viewportDrawsColors: drawsColors,
            engineDrawsSubtitles: engineDrawsSubtitles,
            adjust: state.adjust,
            tracks: state.tracks,
          ),
          subtitleStyle: state.subtitleStyle,
          fit: fit,
          subtitles: subtitles,
          initialSubtitles: initialSubtitles,
          videoRect: videoRect,
          child: child,
        ),
      ),
    ),
  ];
}
