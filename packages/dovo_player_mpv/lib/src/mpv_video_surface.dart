import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit_video/media_kit_video.dart' as mkv;

/// What libmpv's picture paints around the frame. Where the viewport draws the colors the bars are
/// left transparent (the viewport's black shows through), so the color filter tints only the picture.
Color playerMpvFill({required bool drawsColors}) => drawsColors ? const Color(0x00000000) : const Color(0xFF000000);

/// media_kit's own Flutter subtitle view under libmpv's picture: shown only where libmpv doesn't
/// draw the subtitles in the player's style itself ([engineDrawsSubtitles]); both would show every
/// line twice, and the Flutter view ignores the style.
mkv.SubtitleViewConfiguration playerSubtitleView({required bool engineDrawsSubtitles}) =>
    engineDrawsSubtitles ? _noSubtitleView : const mkv.SubtitleViewConfiguration();

const mkv.SubtitleViewConfiguration _noSubtitleView = mkv.SubtitleViewConfiguration(visible: false);

typedef MpvPictureWrapper = Widget Function({
  required Stream<List<String>> subtitles,
  required List<String> initialSubtitles,
  required ValueListenable<Rect?> videoRect,
  required Widget child,
});

/// Renders a [mkv.VideoController] output if [controller] is one, delegating subtitle/color framing
/// to [wrapPicture] so this package does not depend on UI feature packages.
class MpvVideoOutput extends StatelessWidget {
  const MpvVideoOutput({
    super.key,
    required this.controller,
    required this.fit,
    required this.drawsColors,
    required this.engineDrawsSubtitles,
    this.wrapPicture,
  });

  final Object controller;
  final BoxFit fit;
  final bool drawsColors;
  final bool engineDrawsSubtitles;
  final MpvPictureWrapper? wrapPicture;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c is! mkv.VideoController) return const SizedBox.shrink();
    final video = mkv.Video(
      controller: c,
      controls: mkv.NoVideoControls,
      fit: fit,
      fill: playerMpvFill(drawsColors: drawsColors),
      subtitleViewConfiguration: playerSubtitleView(engineDrawsSubtitles: engineDrawsSubtitles),
    );
    final wrap = wrapPicture;
    if (wrap == null) return video;
    return wrap(
      subtitles: c.player.stream.subtitle,
      initialSubtitles: c.player.state.subtitle,
      videoRect: c.rect,
      child: video,
    );
  }
}
