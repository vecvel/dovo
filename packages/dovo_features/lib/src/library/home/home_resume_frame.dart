// OWNER: LNK-01 (docs/v1.2/player/LINK_VIDEOS.md: resume-frame thumbnails)
//
// The resume frame on a Continue watching card: the picture saved when playback stopped
// (player/resume_frames.dart), filling the card's 16:9 frame. The image is keyed by the file's
// path and modification time, so a fresh capture shows at once instead of a cached older picture.
// Until it decodes, or when it doesn't (deleted by the Storage tool's clear, corrupt), the card's
// usual thumbnail shows: the library thumbnail for local files, else the placeholder. Decorative:
// the card labels itself. Nothing is logged (rule 30).

import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart' show incomingLocalPath;
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoIconSizes;
import 'package:flutter/widgets.dart';

import '../../player/resume_frames.dart';
import '../library_format.dart' show mediaIcon;
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart' show ThumbSourceKind;
import 'home_media_card.dart' show HomeMediaPlaceholder;

/// Builds a [LibraryThumbnail] (or [HomeResumeFrame] for remote links) for a
/// [media] item when an image source is available, else null. When [entryId]
/// is supplied (e.g. resolved from `LibraryStore`), reuses the Library's cached
/// thumbnail rather than creating a separate cache entry.
Widget? homeLocalMediaThumbnail(
  MediaRef media, {
  required String idPrefix,
  IconData? fallbackIcon,
  double fallbackIconSize = DovoIconSizes.lg,
  String? entryId,
  DateTime? modifiedAt,
  ResumeFrame? resumeFrame,
}) {
  final icon = fallbackIcon ?? mediaIcon(media);
  if (media.isRemote) {
    if (resumeFrame == null) return null;
    return HomeResumeFrame(
      key: ValueKey('$idPrefix-frame-${media.pathOrUri}'),
      frame: resumeFrame,
      fallback: HomeMediaPlaceholder(icon: icon, iconSize: fallbackIconSize),
    );
  }
  final path = incomingLocalPath(media.pathOrUri);
  if (path == null) return null;
  DateTime? resolvedModified = modifiedAt;
  if (resolvedModified == null) {
    try {
      resolvedModified = File(path).lastModifiedSync();
    } on Object {
      if (resumeFrame == null) return null;
      return HomeResumeFrame(
        key: ValueKey('$idPrefix-frame-$path'),
        frame: resumeFrame,
        fallback: HomeMediaPlaceholder(icon: icon, iconSize: fallbackIconSize),
      );
    }
  }
  return LibraryThumbnail(
    itemId: entryId ?? '$idPrefix:$path',
    source: path,
    modifiedAt: resolvedModified,
    kind: ThumbSourceKind.media,
    placeholder: HomeMediaPlaceholder(icon: icon, iconSize: fallbackIconSize),
  );
}

/// The picture of a Continue watching card: the resume [frame] when there is one (links too),
/// else [library] (the library thumbnail of a local file), else null (the card draws the
/// placeholder with [icon] and the play disc). Under a frame, [library] or the placeholder shows
/// until it decodes and when it fails.
Widget? homeRecentPicture({required ResumeFrame? frame, required Widget? library, required IconData icon}) {
  if (frame == null) return library;
  // One stable widget per card: a fresh capture swaps in once it has decoded, over the previous
  // frame, so returning from the player never flashes the fallback (owner 2026-11-25).
  return HomeResumeFrame(
    key: const ValueKey('home-resume-frame'),
    frame: frame,
    fallback: library ?? HomeMediaPlaceholder(icon: icon),
  );
}

/// The picture of [frame], over [fallback] until (or instead of) the first frame decodes; a newer
/// frame replaces the shown one only once it has decoded.
class HomeResumeFrame extends StatefulWidget {
  /// The resume frame [frame]; [fallback] is the card's thumbnail without it.
  const HomeResumeFrame({super.key, required this.frame, required this.fallback});

  /// The stored frame.
  final ResumeFrame frame;

  /// Shown while the first frame loads and when it fails.
  final Widget fallback;

  @override
  State<HomeResumeFrame> createState() => _HomeResumeFrameState();
}

class _HomeResumeFrameState extends State<HomeResumeFrame> {
  /// Whether a picture has been shown: later frames keep it on screen while they decode.
  bool _shown = false;

  @override
  Widget build(BuildContext context) {
    return Image(
      image: ResumeFrameImage(widget.frame),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      excludeFromSemantics: true,
      frameBuilder: (context, child, loaded, synchronous) {
        if (loaded != null || synchronous) _shown = true;
        return _shown ? child : widget.fallback;
      },
      errorBuilder: (context, error, stackTrace) => widget.fallback,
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
