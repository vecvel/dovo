import 'dart:async';

import 'package:dovo_features/src/player/player_system_port.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_port.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_programs.dart';

/// A played sound: what, where and from how far in.
typedef PlayedSound = ({CareSound sound, CareOutput route, Duration offset});

/// Plays every sound for its length on the test clock; [stop] ends the current one early.
class FakeSpeakerCarePort implements SpeakerCarePort {
  FakeSpeakerCarePort({
    this.headphones = false,
    this.earpiece = true,
    this.mics = const ['bottom', 'front', 'back'],
    this.allowMic = true,
    this.playFails = false,
    this.measurement,
  });

  bool headphones;
  final bool earpiece;
  final List<String> mics;
  bool allowMic;
  bool playFails;
  CareMeasurement? measurement;

  final List<PlayedSound> played = [];
  final List<bool> awake = [];
  final List<({String mic, Duration duration})> recorded = [];
  final List<String> playedRecordings = [];
  final List<CareSound> measured = [];
  int stops = 0;
  int releases = 0;

  Timer? _timer;
  Completer<Object?>? _pending;
  Object? _stoppedValue;

  final _levels = StreamController<double>.broadcast();
  final _interruptions = StreamController<void>.broadcast();
  final _routes = StreamController<CareRoute>.broadcast();

  bool get busy => _pending != null;

  Future<T> _hold<T>(Duration length, T done, T stopped) {
    final completer = Completer<Object?>();
    _pending = completer;
    _stoppedValue = stopped;
    _timer = Timer(length, () {
      _pending = null;
      completer.complete(done);
    });
    return completer.future.then((value) => value as T);
  }

  void _endPending() {
    _timer?.cancel();
    _timer = null;
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) pending.complete(_stoppedValue);
  }

  @override
  Future<bool> play(CareSound sound, {required CareOutput route, Duration offset = Duration.zero}) {
    _endPending();
    played.add((sound: sound, route: route, offset: offset));
    if (playFails) return Future.value(false);
    return _hold(sound.duration - offset, true, false);
  }

  @override
  Future<void> stop() async {
    stops++;
    _endPending();
  }

  @override
  Future<CareRoute> route() async => CareRoute(headphones: headphones, earpiece: earpiece);

  @override
  Future<List<String>> microphones() async => mics;

  @override
  Future<bool> micPermission() async => allowMic;

  @override
  Future<String?> record(String mic, Duration duration) {
    _endPending();
    recorded.add((mic: mic, duration: duration));
    _levels.add(0.6);
    return _hold<String?>(duration, '/tmp/speaker-care-mic.m4a', null);
  }

  @override
  Future<bool> playRecording(String path) {
    _endPending();
    playedRecordings.add(path);
    return _hold(const Duration(seconds: 4), true, false);
  }

  @override
  Future<CareMeasurement?> measure(CareSound sweep, {int bands = 24}) {
    _endPending();
    measured.add(sweep);
    return _hold<CareMeasurement?>(sweep.duration + const Duration(milliseconds: 800), measurement, null);
  }

  @override
  Future<void> keepAwake(bool on) async => awake.add(on);

  @override
  Future<void> release() async => releases++;

  @override
  Stream<double> get micLevels => _levels.stream;

  @override
  Stream<void> get interruptions => _interruptions.stream;

  @override
  Stream<CareRoute> get routeChanges => _routes.stream;

  void interrupt() => _interruptions.add(null);

  void connectHeadphones(bool connected) {
    headphones = connected;
    _routes.add(CareRoute(headphones: connected, earpiece: earpiece));
  }
}

/// The phone's volume, remembered.
class FakeSystemPort extends NoopPlayerSystemPort {
  FakeSystemPort({this.volume = 0.4});

  double volume;
  final List<double> sets = [];

  @override
  bool get supportsSystemVolume => true;

  @override
  Future<double?> systemVolume() async => volume;

  @override
  Future<void> setSystemVolume(double value) async {
    sets.add(value);
    volume = value;
  }
}
