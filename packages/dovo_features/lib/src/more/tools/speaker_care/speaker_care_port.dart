// What Speaker care asks of the phone, through the `dovo/speaker_care` channel that
// ios/Runner/SpeakerCareBridge.swift answers: play one generated sound, record a mic, measure the
// speaker through the mic, and keep the screen awake. Off iOS the tool isn't offered.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../flags.dart';
import 'speaker_care_programs.dart';

/// Where the phone sends its sound.
@immutable
class CareRoute {
  const CareRoute({required this.headphones, this.earpiece = true});

  /// Headphones or a Bluetooth audio device are connected.
  final bool headphones;

  /// The device has an earpiece (iPhones do, iPads don't).
  final bool earpiece;

  static CareRoute fromMap(Object? value) {
    final map = (value as Map?)?.cast<String, Object?>() ?? const {};
    return CareRoute(
      headphones: map['headphones'] == true,
      earpiece: map['earpiece'] != false,
    );
  }
}

/// What Auto check heard: the room's level before the sweep and the level of each band.
@immutable
class CareMeasurement {
  const CareMeasurement({required this.noiseDb, required this.bands});

  final double noiseDb;

  /// Low to high: each band's centre in Hz and the mic's level in dB.
  final List<({double hz, double db})> bands;

  static CareMeasurement? fromMap(Object? value) {
    final map = (value as Map?)?.cast<String, Object?>();
    if (map == null) return null;
    final noise = (map['noise'] as num?)?.toDouble();
    final bands = [
      for (final band in (map['bands'] as List?) ?? const [])
        if (band is List && band.length == 2 && band[0] is num && band[1] is num)
          (hz: (band[0] as num).toDouble(), db: (band[1] as num).toDouble()),
    ];
    if (noise == null || bands.isEmpty) return null;
    return CareMeasurement(noiseDb: noise, bands: bands);
  }
}

abstract class SpeakerCarePort {
  /// Plays [sound] through [route] from [offset]; true when it played to the end, false when it
  /// was stopped or couldn't start.
  Future<bool> play(CareSound sound, {required CareOutput route, Duration offset = Duration.zero});

  /// Stops whatever is playing or recording.
  Future<void> stop();

  Future<CareRoute> route();

  /// The built-in mics that can be picked: some of "bottom", "front", "back".
  Future<List<String>> microphones();

  /// Asks for the microphone once; true when it may be used.
  Future<bool> micPermission();

  /// Records [duration] from [mic]; the file's path, or null when stopped or refused.
  Future<String?> record(String mic, Duration duration);

  /// Plays a recording through the speaker; true when it played to the end.
  Future<bool> playRecording(String path);

  /// Plays [sweep] through the speaker while the bottom mic listens.
  Future<CareMeasurement?> measure(CareSound sweep, {int bands = 24});

  Future<void> keepAwake(bool on);

  /// Stops everything and hands the audio back to other apps.
  Future<void> release();

  /// The mic's level (0–1) while recording.
  Stream<double> get micLevels;

  /// A call, Siri or another app took the audio; whatever was playing has stopped.
  Stream<void> get interruptions;

  Stream<CareRoute> get routeChanges;
}

/// The iOS channel.
class ChannelSpeakerCarePort implements SpeakerCarePort {
  ChannelSpeakerCarePort({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('dovo/speaker_care') {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final _levels = StreamController<double>.broadcast();
  final _interruptions = StreamController<void>.broadcast();
  final _routes = StreamController<CareRoute>.broadcast();

  Future<dynamic> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'micLevel':
        final value = (call.arguments as num?)?.toDouble();
        if (value != null && !value.isNaN) _levels.add(value.clamp(0.0, 1.0));
      case 'interrupted':
        _interruptions.add(null);
      case 'routeChanged':
        _routes.add(CareRoute.fromMap(call.arguments));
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
  Future<bool> play(CareSound sound, {required CareOutput route, Duration offset = Duration.zero}) async =>
      await _invoke<bool>('play', {...sound.toMap(), 'route': route.name, 'offsetMs': offset.inMilliseconds}) ?? false;

  @override
  Future<void> stop() => _invoke<void>('stop');

  @override
  Future<CareRoute> route() async => CareRoute.fromMap(await _invoke<Object>('route'));

  @override
  Future<List<String>> microphones() async =>
      [...?(await _invoke<List<Object?>>('microphones'))?.whereType<String>()];

  @override
  Future<bool> micPermission() async => await _invoke<bool>('micPermission') ?? false;

  @override
  Future<String?> record(String mic, Duration duration) =>
      _invoke<String>('record', {'mic': mic, 'durationMs': duration.inMilliseconds});

  @override
  Future<bool> playRecording(String path) async => await _invoke<bool>('playRecording', {'path': path}) ?? false;

  @override
  Future<CareMeasurement?> measure(CareSound sweep, {int bands = 24}) async =>
      CareMeasurement.fromMap(await _invoke<Object>('measure', {...sweep.toMap(), 'bands': bands}));

  @override
  Future<void> keepAwake(bool on) => _invoke<void>('keepAwake', {'on': on});

  @override
  Future<void> release() => _invoke<void>('release');

  @override
  Stream<double> get micLevels => _levels.stream;

  @override
  Stream<void> get interruptions => _interruptions.stream;

  @override
  Stream<CareRoute> get routeChanges => _routes.stream;
}

bool get _isFlutterTest => !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

/// Speaker care runs on iOS; elsewhere (and in tests, which override it) there is no port.
final speakerCarePortProvider = Provider<SpeakerCarePort?>((ref) {
  if (kIsWeb || _isFlutterTest || defaultTargetPlatform != TargetPlatform.iOS) return null;
  return ChannelSpeakerCarePort();
});

/// More › Tools lists Speaker care: the build has the tool and the platform plays it.
final speakerCareAvailableProvider =
    Provider<bool>((ref) => FeatureFlags.speakerCareEnabled && ref.watch(speakerCarePortProvider) != null);
