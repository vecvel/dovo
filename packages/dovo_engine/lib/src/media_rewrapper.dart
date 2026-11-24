// MKV / WebM → MP4 without re-encoding the picture (docs/v1.2/player/NATIVE_ENGINE.md, foundation):
// dovo_avplayer's native rewrap writer behind a small Dart interface, used by the editor's import of
// MKV files and the library's Save as MP4 / Save to Photos. Nothing is logged (rule 30).

import 'package:dovo_avplayer/dovo_avplayer.dart';

import 'av_player_engine.dart';

/// How a rewrap ended.
final class RewrapOutcome {
  const RewrapOutcome({required this.ok, this.error, this.duration = Duration.zero, this.width = 0, this.height = 0});

  final bool ok;

  /// `unsupported`, `read`, `write` or `cancelled` when not [ok].
  final String? error;
  final Duration duration;
  final int width;
  final int height;

  bool get cancelled => error == 'cancelled';
}

/// Rewraps a video into an MP4.
abstract interface class MediaRewrapper {
  /// Whether [path] can be rewrapped (a local MKV / WebM the native engine reads).
  Future<bool> canRewrap(String path);

  /// Writes [inputPath] as an MP4 at [outputPath]; [onProgress] gets 0–1. Cancel with [cancel]
  /// (the job id passed back through [onStart]).
  Future<RewrapOutcome> rewrap(
    String inputPath,
    String outputPath, {
    void Function(double fraction)? onProgress,
    void Function(Future<void> Function() cancel)? onStart,
  });
}

/// The extensions a rewrap applies to.
const Set<String> rewrappableExtensions = {'mkv', 'webm'};

/// Whether [path] has a rewrappable extension (the native check decides for sure).
bool isRewrappablePath(String path) {
  final dot = path.lastIndexOf('.');
  return dot > 0 && rewrappableExtensions.contains(path.substring(dot + 1).toLowerCase());
}

/// [MediaRewrapper] through dovo_avplayer (iOS).
final class NativeMediaRewrapper implements MediaRewrapper {
  NativeMediaRewrapper({PigeonAvPlayerHost? host}) : _host = host ?? PigeonAvPlayerHost.instance;

  final PigeonAvPlayerHost _host;
  static int _jobs = 0;

  @override
  Future<bool> canRewrap(String path) async {
    if (!isRewrappablePath(path)) return false;
    try {
      return await _host.canRewrap(path);
    } on Object {
      return false;
    }
  }

  @override
  Future<RewrapOutcome> rewrap(
    String inputPath,
    String outputPath, {
    void Function(double fraction)? onProgress,
    void Function(Future<void> Function() cancel)? onStart,
  }) async {
    final job = 'rewrap-${DateTime.now().microsecondsSinceEpoch}-${_jobs++}';
    onStart?.call(() => _host.cancelRewrap(job));
    try {
      final r = await _host.rewrap(RewrapRequest(jobId: job, inputPath: inputPath, outputPath: outputPath),
          onProgress: onProgress);
      return RewrapOutcome(
        ok: r.ok,
        error: r.errorCode,
        duration: Duration(milliseconds: r.durationMs),
        width: r.width,
        height: r.height,
      );
    } on Object {
      return const RewrapOutcome(ok: false, error: 'write');
    }
  }
}
