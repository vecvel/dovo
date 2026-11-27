// LNK-01 test fakes: a frame encoder that copies the picture, a gate to hold a write in flight,
// a thumbnail generator recording requests, an engine counting screenshot requests and decoded
// player states.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_library_native/dovo_library_native.dart';

/// Holds an encode until [open].
final class Gate {
  final Completer<void> _completer = Completer<void>();

  Future<void> get future => _completer.future;

  void open() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

/// Copies the source picture to the output (no scaling); records each call.
final class FakeFrameEncoder implements ResumeFrameEncoder {
  final List<({String sourcePath, String outputPath, int maxSide, double quality})> calls = [];

  /// Fails every encode while true.
  bool fail = false;

  /// Holds encodes until opened.
  Gate? gate;

  /// Completes when an encode starts.
  final Completer<void> started = Completer<void>();

  @override
  Future<bool> encode({
    required String sourcePath,
    required String outputPath,
    required int maxSide,
    required double quality,
  }) async {
    calls.add((sourcePath: sourcePath, outputPath: outputPath, maxSide: maxSide, quality: quality));
    if (!started.isCompleted) started.complete();
    await gate?.future;
    if (fail) return false;
    await File(sourcePath).copy(outputPath);
    return true;
  }
}

/// Records media thumbnail requests; writes nothing.
final class FakeThumbnailGenerator implements ThumbnailGenerator {
  final List<({String source, int width, int height, NativeThumbnailMode mode, NativeThumbnailFormat format, double quality})>
      requests = [];

  /// Throws on the next request.
  bool throwOnNext = false;

  @override
  Future<NativeThumbnail> mediaThumbnail({
    required String requestId,
    required String source,
    required int width,
    required int height,
    required String outputPath,
    NativeThumbnailMode mode = NativeThumbnailMode.fill,
    NativeThumbnailFormat format = NativeThumbnailFormat.jpeg,
    double quality = 0.8,
    bool trimBorders = false,
  }) async {
    if (throwOnNext) {
      throwOnNext = false;
      throw const LibraryNativeException(LibraryNativeErrorCode.ioError, 'corrupt');
    }
    requests.add((source: source, width: width, height: height, mode: mode, format: format, quality: quality));
    return NativeThumbnail(path: outputPath, width: width, height: height ~/ 2, format: format);
  }

  @override
  Future<NativeThumbnail?> documentThumbnail({
    required String requestId,
    required String path,
    required int width,
    required int height,
    required String outputPath,
    double scale = 1,
    NativeThumbnailFormat format = NativeThumbnailFormat.jpeg,
    double quality = 0.8,
  }) async =>
      null;

  @override
  Future<void> cancel(String requestId) async {}

  @override
  Future<void> updateCaching({
    required List<String> start,
    required List<String> stop,
    required int width,
    required int height,
    NativeThumbnailMode mode = NativeThumbnailMode.fill,
  }) async {}
}

/// The fake engine, counting screenshot requests (the `includeSubtitles` of each) and answering
/// [bytes].
final class CountingEngine extends FakePlaybackEngine {
  CountingEngine({this.bytes});

  /// The picture answered; null answers no picture.
  Uint8List? bytes;

  /// `includeSubtitles` of every screenshot request, in order.
  final List<bool> calls = [];

  @override
  Future<Uint8List?> screenshot({bool includeSubtitles = true}) async {
    calls.add(includeSubtitles);
    return bytes;
  }
}

/// A local media ref for [path].
MediaRef localMedia(String path) => LibraryRepository.mediaRefForFile(path);

/// A player state with [media] decoded: playing at 10 s of 10 min with one video track selected.
PlayerState decodedState(
  MediaRef media, {
  PlaybackStatus status = PlaybackStatus.playing,
  Duration position = const Duration(seconds: 10),
  Duration duration = const Duration(minutes: 10),
  bool videoTracks = true,
  String? selectedVideo = '1',
}) {
  return PlayerState(
    currentMediaRef: media,
    status: status,
    position: position,
    duration: duration,
    tracks: TrackSelection(
      videoTracks: [if (videoTracks) const MediaTrack(id: '1', type: TrackType.video, width: 1920, height: 1080)],
      audioTracks: const [MediaTrack(id: '1', type: TrackType.audio)],
      selectedVideoTrackId: videoTracks ? selectedVideo : null,
      selectedAudioTrackId: '1',
    ),
  );
}
