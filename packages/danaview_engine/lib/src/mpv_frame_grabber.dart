import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;

import 'mpv_playback_engine.dart';

/// Reads one frame of a video file with libmpv, for thumbnails of files the platform thumbnailers
/// can't open (MKV, WebM, AVI and other containers AVFoundation doesn't read).
///
/// One muted, paused player is reused for every request; requests run one at a time. The frame is
/// taken about a tenth of the way in (at most 30 s), scaled to [grab]'s `maxPixels` on its longest
/// side and written as PNG. Nothing here logs paths (rule 30).
final class MpvFrameGrabber {
  /// A grabber; [timeout] bounds each request.
  MpvFrameGrabber({this.timeout = const Duration(seconds: 12)});

  /// The longest a request may take.
  final Duration timeout;

  mk.Player? _player;
  // Kept alive with the player: media_kit only gives frames to a player with a video output.
  // ignore: unused_field
  mkv.VideoController? _controller;
  Future<void> _tail = Future<void>.value();
  bool _disposed = false;

  /// Writes a frame of [path] to [outputPath]; false when none could be read in time.
  Future<bool> grab({required String path, required int maxPixels, required String outputPath}) {
    final result = _tail.then((_) => _grab(path, maxPixels, outputPath).timeout(timeout, onTimeout: () => false));
    _tail = result.then((_) {}, onError: (Object _) {});
    return result.catchError((Object _) => false);
  }

  Future<void> _ensurePlayer() async {
    if (_player != null) return;
    mk.MediaKit.ensureInitialized();
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(logLevel: mk.MPVLogLevel.error, bufferSize: 8 * 1024 * 1024),
    );
    _player = player;
    _controller = mkv.VideoController(
      player,
      configuration: const mkv.VideoControllerConfiguration(enableHardwareAcceleration: false, width: 64, height: 64),
    );
    final dynamic native = player.platform;
    for (final (k, v) in [
      ('mute', 'yes'),
      ('aid', 'no'),
      ('sid', 'no'),
      ('keep-open', 'yes'),
      ('hr-seek', 'yes'),
      ('cache', 'no'),
      ('sub-auto', 'no'),
      ('audio-file-auto', 'no'),
      ('hwdec', MpvPlaybackEngine.hwdecFor('auto-safe')),
      ('screenshot-format', 'png'),
    ]) {
      try {
        await native.setProperty(k, v);
      } on Object {
        // Optional tuning.
      }
    }
  }

  Future<bool> _grab(String path, int maxPixels, String outputPath) async {
    if (_disposed || !File(path).existsSync()) return false;
    await _ensurePlayer();
    final player = _player!;
    final dynamic native = player.platform;
    final shot = '${Directory.systemTemp.path}/dv_frame_${identityHashCode(this)}_${outputPath.hashCode}.png';
    try {
      await player.open(mk.Media(path), play: false);
      final duration = await _firstDuration(player);
      // Files whose only video track is marked forced get no video track by default.
      await selectUnselectedTracks(native, audio: false);
      if (duration > Duration.zero) {
        final at = Duration(milliseconds: math.min(duration.inMilliseconds ~/ 10, 30000));
        await player.seek(at);
      }
      // The decoder needs a moment after open/seek; retry until a frame is there.
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final w = int.tryParse('${await native.getProperty('video-params/w')}') ?? 0;
        if (w <= 0) continue;
        try {
          await native.command(['screenshot-to-file', shot, 'video']);
        } on Object {
          continue;
        }
        final f = File(shot);
        if (f.existsSync() && f.lengthSync() > 0) return await _writeScaled(await f.readAsBytes(), maxPixels, outputPath);
      }
      return false;
    } finally {
      try {
        if (File(shot).existsSync()) File(shot).deleteSync();
      } on Object {
        // Temporary file.
      }
      try {
        await player.stop();
      } on Object {
        // Next request reopens.
      }
    }
  }

  Future<Duration> _firstDuration(mk.Player player) async {
    if (player.state.duration > Duration.zero) return player.state.duration;
    try {
      return await player.stream.duration.firstWhere((d) => d > Duration.zero).timeout(const Duration(seconds: 4));
    } on Object {
      return Duration.zero;
    }
  }

  static Future<bool> _writeScaled(Uint8List png, int maxPixels, String outputPath) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(png);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final scale = math.min(1.0, maxPixels / math.max(descriptor.width, descriptor.height));
    final codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    final frame = await codec.getNextFrame();
    final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
    frame.image.dispose();
    codec.dispose();
    descriptor.dispose();
    buffer.dispose();
    if (data == null) return false;
    await File(outputPath).writeAsBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), flush: true);
    return true;
  }

  /// Releases the player.
  Future<void> dispose() async {
    _disposed = true;
    await _tail;
    await _player?.dispose();
    _player = null;
    _controller = null;
  }
}
