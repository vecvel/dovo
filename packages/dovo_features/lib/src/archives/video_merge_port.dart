import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Result of merging multiple playable video inputs into a single MP4 file.
final class VideoMergeResult {
  const VideoMergeResult.done(String this.outputPath)
      : error = null,
        cancelled = false;

  const VideoMergeResult.failed({this.error, this.cancelled = false})
      : outputPath = null;

  final String? outputPath;
  final String? error;
  final bool cancelled;

  bool get ok => outputPath != null;
}

/// Platform port that concatenates compatible video clips into a single `.mp4`.
abstract interface class VideoMergePort {
  /// Merges [inputPathOrUris] sequentially into [outputPath].
  /// Inputs can be local file paths or loopback `http://127.0.0.1:...` URIs.
  Future<VideoMergeResult> mergeToMp4(
    List<String> inputPathOrUris,
    String outputPath, {
    void Function(double progress)? onProgress,
  });

  /// Requests cancellation of the currently active merge, if any.
  Future<void> cancelMerge();
}

/// Default method-channel implementation backed by native AVFoundation on Apple
/// (`AVMutableComposition` + `AVAssetExportSession`) and `MediaMuxer` on Android.
final class MethodChannelVideoMergePort implements VideoMergePort {
  static const MethodChannel _channel = MethodChannel('dovo/video_merge');

  @override
  Future<VideoMergeResult> mergeToMp4(
    List<String> inputPathOrUris,
    String outputPath, {
    void Function(double progress)? onProgress,
  }) async {
    if (inputPathOrUris.length < 2) {
      return const VideoMergeResult.failed(
        error: 'At least two videos are required to merge.',
      );
    }
    try {
      onProgress?.call(0.1);
      final ok = await _channel.invokeMethod<bool>('mergeVideos', {
        'inputs': inputPathOrUris,
        'outputPath': outputPath,
      });
      onProgress?.call(1.0);
      if (ok == true) {
        return VideoMergeResult.done(outputPath);
      }
      return const VideoMergeResult.failed(
        error: 'Could not merge videos into MP4.',
      );
    } on PlatformException catch (e) {
      if (e.code == 'MERGE_CANCELLED') {
        return const VideoMergeResult.failed(cancelled: true);
      }
      return VideoMergeResult.failed(error: e.message ?? e.code);
    } on MissingPluginException {
      return const VideoMergeResult.failed(
        error: 'Video merging is not available on this platform.',
      );
    }
  }

  @override
  Future<void> cancelMerge() async {
    try {
      await _channel.invokeMethod<void>('cancelMerge');
    } on MissingPluginException {
      // Ignored on platforms without native video merge plugin.
    } on PlatformException {
      // Ignored during teardown/cancellation.
    }
  }
}

final videoMergePortProvider = Provider<VideoMergePort?>(
  (ref) => MethodChannelVideoMergePort(),
);
