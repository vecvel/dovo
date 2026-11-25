// OWNER: NAT-02
//
// Rewrapping a video into an MP4 (docs/v1.2/player/NATIVE_ENGINE.md, foundation): an MKV, WebM,
// TS, AVI or FLV the native engine reads becomes an MP4 with the picture copied as is (audio AAC). The app root
// provides it on iOS with the native engine on; null hides "Save as MP4", leaves Save to Photos as
// it was, and keeps the editor's "can't edit MKV" message. One port serves the library and the
// editor's import. Nothing is logged (rule 30).

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Lets a caller stop a running rewrap.
final class RewrapCancellation {
  Future<void> Function()? _cancel;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  /// Called by the port with the way to stop the job.
  void attach(Future<void> Function() cancel) {
    _cancel = cancel;
    if (_cancelled) cancel();
  }

  Future<void> cancel() async {
    _cancelled = true;
    await _cancel?.call();
  }
}

/// How a rewrap ended: the MP4's [path], or why there is none.
final class RewrapToMp4 {
  const RewrapToMp4.done(String this.path) : cancelled = false;
  const RewrapToMp4.failed({this.cancelled = false}) : path = null;

  final String? path;
  final bool cancelled;
  bool get ok => path != null;
}

abstract interface class MediaRewrapPort {
  /// Whether [path] looks like a file this port rewraps (by extension; the rewrap decides for sure).
  bool handles(String path);

  /// Writes [path] as an MP4 named after it, in [outputDir] or (null) a temporary folder of the
  /// port's, and returns the new file.
  Future<RewrapToMp4> toMp4(String path, {String? outputDir, void Function(double fraction)? onProgress,
      RewrapCancellation? cancellation});
}

/// The rewrap port, or null where there is none.
final mediaRewrapPortProvider = Provider<MediaRewrapPort?>((ref) => null);

/// [name] with its extension replaced by `.mp4`.
String mp4NameFor(String name) {
  final dot = name.lastIndexOf('.');
  return '${dot > 0 ? name.substring(0, dot) : name}.mp4';
}

/// A fresh temporary folder for rewrapped files (the caller deletes it).
Future<Directory> rewrapTempDir() => Directory.systemTemp.createTemp('dovo_rewrap_');
