// What the player asks of the phone itself, through the `dovo/player_system` channel that
// ios/Runner/AppDelegate.swift answers: the screen brightness (left-side swipe), the playback audio
// session (plays with the silent switch on and, as an option, in the background), and the
// lock-screen / Control Center Now Playing card with its remote commands. Off iOS every call is a
// no-op and [PlayerSystemPort.supportsBrightness] is false, so the gestures and options it backs
// are hidden there.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the lock screen shows for the playing video.
@immutable
class NowPlayingInfo {
  const NowPlayingInfo({
    required this.title,
    required this.duration,
    required this.position,
    required this.rate,
    this.hasNext = false,
    this.hasPrevious = false,
    this.artworkPath,
  });

  final String title;
  final Duration duration;
  final Duration position;

  /// 0 while paused, otherwise the playback speed.
  final double rate;
  final bool hasNext;
  final bool hasPrevious;

  /// A local image for the card and the Dynamic Island (the video's frame), or null for the app
  /// logo. Never logged (rule 30).
  final String? artworkPath;

  Map<String, Object> toMap() => {
        'title': title,
        'durationMs': duration.inMilliseconds,
        'positionMs': position.inMilliseconds,
        'rate': rate,
        'hasNext': hasNext,
        'hasPrevious': hasPrevious,
        if (artworkPath != null) 'artworkPath': artworkPath!,
      };

  @override
  bool operator ==(Object other) =>
      other is NowPlayingInfo &&
      other.title == title &&
      other.duration == duration &&
      other.position == position &&
      other.rate == rate &&
      other.hasNext == hasNext &&
      other.hasPrevious == hasPrevious &&
      other.artworkPath == artworkPath;

  @override
  int get hashCode => Object.hash(title, duration, position, rate, hasNext, hasPrevious, artworkPath);
}

/// The Now Playing artwork of a video: its resume [frame] (the picture saved for Continue
/// watching) when there is one, else its [posterPath], else null (the native side shows the app
/// logo). Only absolute local paths go over the channel.
String? nowPlayingArtworkPath({String? frame, String? posterPath}) {
  for (final path in [frame, posterPath]) {
    if (path != null && path.startsWith('/')) return path;
  }
  return null;
}

/// A lock-screen or Control Center button.
sealed class RemoteCommand {
  const RemoteCommand();
}

class RemotePlay extends RemoteCommand {
  const RemotePlay();
}

class RemotePause extends RemoteCommand {
  const RemotePause();
}

class RemoteTogglePlay extends RemoteCommand {
  const RemoteTogglePlay();
}

class RemoteNext extends RemoteCommand {
  const RemoteNext();
}

class RemotePrevious extends RemoteCommand {
  const RemotePrevious();
}

class RemoteSeekTo extends RemoteCommand {
  const RemoteSeekTo(this.position);
  final Duration position;
}

class RemoteSkip extends RemoteCommand {
  const RemoteSkip(this.delta);
  final Duration delta;
}

abstract class PlayerSystemPort {
  /// Whether [setBrightness] changes the screen.
  bool get supportsBrightness;

  /// Whether the background playback option applies (phones with a playback audio session).
  bool get supportsBackgroundAudio;

  /// 0–1, or null when unknown.
  Future<double?> brightness();

  Future<void> setBrightness(double value);

  /// Playback audio session plus the remote commands; the player calls it when it opens.
  Future<void> activate();

  /// Clears Now Playing, drops the remote commands and lets other apps' audio resume.
  Future<void> deactivate();

  Future<void> updateNowPlaying(NowPlayingInfo info);

  Stream<RemoteCommand> get commands;
}

/// Off iOS (and in tests): nothing to drive.
class NoopPlayerSystemPort implements PlayerSystemPort {
  const NoopPlayerSystemPort();

  @override
  bool get supportsBrightness => false;

  @override
  bool get supportsBackgroundAudio => false;

  @override
  Future<double?> brightness() async => null;

  @override
  Future<void> setBrightness(double value) async {}

  @override
  Future<void> activate() async {}

  @override
  Future<void> deactivate() async {}

  @override
  Future<void> updateNowPlaying(NowPlayingInfo info) async {}

  @override
  Stream<RemoteCommand> get commands => const Stream.empty();
}

/// The iOS channel.
class ChannelPlayerSystemPort implements PlayerSystemPort {
  ChannelPlayerSystemPort({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('dovo/player_system') {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final StreamController<RemoteCommand> _commands = StreamController<RemoteCommand>.broadcast();

  @override
  bool get supportsBrightness => true;

  @override
  bool get supportsBackgroundAudio => true;

  Future<dynamic> _onCall(MethodCall call) async {
    if (call.method != 'remoteCommand') return null;
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    final command = parseRemoteCommand(args);
    if (command != null) _commands.add(command);
    return null;
  }

  Future<T?> _invoke<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<double?> brightness() async => (await _invoke<num>('getBrightness'))?.toDouble();

  @override
  Future<void> setBrightness(double value) => _invoke<void>('setBrightness', {'value': value.clamp(0.0, 1.0)});

  @override
  Future<void> activate() => _invoke<void>('activate');

  @override
  Future<void> deactivate() => _invoke<void>('deactivate');

  @override
  Future<void> updateNowPlaying(NowPlayingInfo info) => _invoke<void>('setNowPlaying', info.toMap());

  @override
  Stream<RemoteCommand> get commands => _commands.stream;
}

/// Reads a `remoteCommand` call's arguments.
RemoteCommand? parseRemoteCommand(Map<String, Object?> args) {
  final ms = (args['positionMs'] as num?)?.toInt();
  return switch (args['command']) {
    'play' => const RemotePlay(),
    'pause' => const RemotePause(),
    'toggle' => const RemoteTogglePlay(),
    'next' => const RemoteNext(),
    'previous' => const RemotePrevious(),
    'seek' when ms != null => RemoteSeekTo(Duration(milliseconds: ms)),
    'skip' when ms != null => RemoteSkip(Duration(milliseconds: ms)),
    _ => null,
  };
}

bool get _isFlutterTest => !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

final playerSystemPortProvider = Provider<PlayerSystemPort>((ref) {
  if (kIsWeb || _isFlutterTest || defaultTargetPlatform != TargetPlatform.iOS) return const NoopPlayerSystemPort();
  return ChannelPlayerSystemPort();
});

/// Whether the top bar shows the AirPlay route button (an `AVRoutePickerView` platform view).
final playerAirPlayAvailableProvider = Provider<bool>((ref) {
  return !kIsWeb && !_isFlutterTest && defaultTargetPlatform == TargetPlatform.iOS;
});
