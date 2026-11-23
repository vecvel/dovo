// OWNER: LNK-01 (docs/v1.2/player/LINK_VIDEOS.md: resume-frame thumbnails)
//
// The resume frame on a Continue watching card: the picture saved when playback stopped
// (player/resume_frames.dart), filling the card's 16:9 frame. The image is keyed by the file's
// path and modification time, so a fresh capture shows at once instead of a cached older picture.
// Until it decodes, or when it doesn't (deleted by the Storage tool's clear, corrupt), the card's
// usual thumbnail shows: the library thumbnail for local files, else the placeholder. Decorative:
// the card labels itself. Nothing is logged (rule 30).

import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../player/resume_frames.dart';
import 'home_media_card.dart' show HomeMediaPlaceholder;

/// The picture of a Continue watching card: the resume [frame] when there is one (links too),
/// else [library] (the library thumbnail of a local file), else null (the card draws the
/// placeholder with [icon] and the play disc). Under a frame, [library] or the placeholder shows
/// until it decodes and when it fails.
Widget? homeRecentPicture({required ResumeFrame? frame, required Widget? library, required IconData icon}) {
  if (frame == null) return library;
  return HomeResumeFrame(
    key: ValueKey('home-resume-frame-${frame.modified.microsecondsSinceEpoch}'),
    frame: frame,
    fallback: library ?? HomeMediaPlaceholder(icon: icon),
  );
}

/// The picture of [frame], over [fallback] until (or instead of) it decodes.
class HomeResumeFrame extends StatelessWidget {
  /// The resume frame [frame]; [fallback] is the card's thumbnail without it.
  const HomeResumeFrame({super.key, required this.frame, required this.fallback});

  /// The stored frame.
  final ResumeFrame frame;

  /// Shown while the frame loads and when it fails.
  final Widget fallback;

  @override
  Widget build(BuildContext context) {
    return Image(
      image: ResumeFrameImage(frame),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      excludeFromSemantics: true,
      frameBuilder: (context, child, loaded, synchronous) =>
          loaded == null && !synchronous ? fallback : child,
      errorBuilder: (context, error, stackTrace) => fallback,
    );
  }
}

/// A [FileImage] keyed by path and modification time: a rewritten frame is a new image.
@immutable
class ResumeFrameImage extends FileImage {
  /// The image of [frame].
  ResumeFrameImage(this.frame) : super(File(frame.path));

  /// The frame shown.
  final ResumeFrame frame;

  @override
  bool operator ==(Object other) =>
      other.runtimeType == runtimeType && other is ResumeFrameImage && other.frame == frame && other.scale == scale;

  @override
  int get hashCode => Object.hash(frame, scale);

  // Never prints the path (rule 30).
  @override
  String toString() => 'ResumeFrameImage(${frame.modified.millisecondsSinceEpoch})';
}
