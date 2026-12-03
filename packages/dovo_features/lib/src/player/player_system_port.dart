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

  /// Whether 0–100 % volume maps to the device's OS media volume (phones).
  bool get supportsSystemVolume;

  /// 0–1, or null when unknown.
  Future<double?> brightness();

  Future<void> setBrightness(double value);

  /// Current OS media volume, 0–1, or null when unknown/unsupported.
  Future<double?> systemVolume();

  /// Sets the OS media volume silently, 0–1.
  Future<void> setSystemVolume(double value);

  /// External OS media volume updates (physical Volume Up/Down buttons), 0–1.
  Stream<double> get systemVolumes;

  /// Playback audio session plus the remote commands; the player calls it when it opens.
  Future<void> activate();

  /// Clears Now Playing, drops the remote commands and lets other apps' audio resume.
  Future<void> deactivate();

  Future<void> updateNowPlaying(NowPlayingInfo info);

  Stream<RemoteCommand> get commands;
}

/// Off mobile (and in tests): nothing to drive.
class NoopPlayerSystemPort implements PlayerSystemPort {
  const NoopPlayerSystemPort();

  @override
  bool get supportsBrightness => false;

  @override
  bool get supportsBackgroundAudio => false;

  @override
  bool get supportsSystemVolume => false;

  @override
  Future<double?> brightness() async => null;

  @override
  Future<void> setBrightness(double value) async {}

  @override
  Future<double?> systemVolume() async => null;

  @override
  Future<void> setSystemVolume(double value) async {}

  @override
  Stream<double> get systemVolumes => const Stream.empty();

  @override
  Future<void> activate() async {}

  @override
  Future<void> deactivate() async {}

  @override
  Future<void> updateNowPlaying(NowPlayingInfo info) async {}

  @override
  Stream<RemoteCommand> get commands => const Stream.empty();
}

/// The mobile system channel (`dovo/player_system` on iOS and Android).
class ChannelPlayerSystemPort implements PlayerSystemPort {
  ChannelPlayerSystemPort({
    MethodChannel? channel,
    this.supportsBrightness = true,
    this.supportsBackgroundAudio = true,
    this.supportsSystemVolume = true,
  }) : _channel = channel ?? const MethodChannel('dovo/player_system') {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final StreamController<RemoteCommand> _commands = StreamController<RemoteCommand>.broadcast();
  final StreamController<double> _systemVolumes = StreamController<double>.broadcast();

  @override
  final bool supportsBrightness;

  @override
  final bool supportsBackgroundAudio;

  @override
  final bool supportsSystemVolume;

  Future<dynamic> _onCall(MethodCall call) async {
    if (call.method == 'remoteCommand') {
      final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
      final command = parseRemoteCommand(args);
      if (command != null) _commands.add(command);
      return null;
    }
    if (call.method == 'systemVolumeChanged') {
      final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
      final value = (args['value'] as num?)?.toDouble();
      if (value != null && !value.isNaN) {
        _systemVolumes.add(value.clamp(0.0, 1.0));
      }
      return null;
    }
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
  Future<double?> systemVolume() async => (await _invoke<num>('getSystemVolume'))?.toDouble().clamp(0.0, 1.0);

  @override
  Future<void> setSystemVolume(double value) => _invoke<void>('setSystemVolume', {'value': value.clamp(0.0, 1.0)});

  @override
  Stream<double> get systemVolumes => _systemVolumes.stream;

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
  if (kIsWeb || _isFlutterTest) return const NoopPlayerSystemPort();
  if (defaultTargetPlatform == TargetPlatform.iOS) {
    return ChannelPlayerSystemPort(
      supportsBrightness: true,
      supportsBackgroundAudio: true,
      supportsSystemVolume: true,
    );
  }
  if (defaultTargetPlatform == TargetPlatform.android) {
    return ChannelPlayerSystemPort(
      supportsBrightness: false,
      supportsBackgroundAudio: false,
      supportsSystemVolume: true,
    );
  }
  return const NoopPlayerSystemPort();
});

/// Whether the top bar shows the AirPlay route button (an `AVRoutePickerView` platform view).
final playerAirPlayAvailableProvider = Provider<bool>((ref) {
  return !kIsWeb && !_isFlutterTest && defaultTargetPlatform == TargetPlatform.iOS;
});
