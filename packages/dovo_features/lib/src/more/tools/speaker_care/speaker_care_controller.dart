// Runs a Speaker care program step by step, and keeps what the screen's bottom line shows (the
// last clean and the Auto check scores) and the speaker's rest after a clean.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../player/player_system_port.dart';
import 'speaker_care_port.dart';
import 'speaker_care_programs.dart';

/// The current time (overridden in tests).
final speakerCareClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// 0–100: how far each band of [measurement] stands above the room. A band 6 dB over the room
/// counts nothing, 36 dB or more counts fully; a muffled or quiet speaker loses its high bands.
int autoCheckScore(CareMeasurement measurement) {
  if (measurement.bands.isEmpty) return 0;
  var sum = 0.0;
  for (final band in measurement.bands) {
    sum += ((band.db - measurement.noiseDb - 6) / 30).clamp(0.0, 1.0);
  }
  return (100 * sum / measurement.bands.length).round();
}

// Records.

@immutable
class CareRecords {
  const CareRecords({this.lastCleaned, this.score, this.previousScore});

  final DateTime? lastCleaned;

  /// The latest Auto check score, and the one before it.
  final int? score;
  final int? previousScore;
}

/// The records in SharedPreferences; unreadable values read as none.
class CareRecordsStore {
  CareRecordsStore({Future<SharedPreferences> Function()? prefs}) : _prefs = prefs ?? SharedPreferences.getInstance;

  static const String cleanedKey = 'speakerCare.lastCleaned';
  static const String scoreKey = 'speakerCare.score';
  static const String previousKey = 'speakerCare.previousScore';

  final Future<SharedPreferences> Function() _prefs;

  Future<CareRecords> load() async {
    try {
      final prefs = await _prefs();
      final cleaned = prefs.getInt(cleanedKey);
      return CareRecords(
        lastCleaned: cleaned == null ? null : DateTime.fromMillisecondsSinceEpoch(cleaned),
        score: prefs.getInt(scoreKey),
        previousScore: prefs.getInt(previousKey),
      );
    } catch (_) {
      return const CareRecords();
    }
  }

  Future<void> save(CareRecords records) async {
    try {
      final prefs = await _prefs();
      Future<void> put(String key, int? value) => value == null ? prefs.remove(key) : prefs.setInt(key, value);
      await put(cleanedKey, records.lastCleaned?.millisecondsSinceEpoch);
      await put(scoreKey, records.score);
      await put(previousKey, records.previousScore);
    } catch (_) {
      // The screen keeps showing them for this session.
    }
  }
}

final speakerCareStoreProvider = Provider<CareRecordsStore>((ref) => CareRecordsStore());

class CareRecordsNotifier extends AsyncNotifier<CareRecords> {
  @override
  Future<CareRecords> build() => ref.read(speakerCareStoreProvider).load();

  Future<void> cleaned() => _update((r) => CareRecords(
        lastCleaned: ref.read(speakerCareClockProvider)(),
        score: r.score,
        previousScore: r.previousScore,
      ));

  Future<void> scored(int score) => _update((r) => CareRecords(
        lastCleaned: r.lastCleaned,
        score: score,
        previousScore: r.score,
      ));

  Future<void> _update(CareRecords Function(CareRecords current) change) async {
    final next = change(state.value ?? await future);
    state = AsyncData(next);
    await ref.read(speakerCareStoreProvider).save(next);
  }
}

final speakerCareRecordsProvider = AsyncNotifierProvider<CareRecordsNotifier, CareRecords>(CareRecordsNotifier.new);

/// When the speaker may be cleaned again, or null when it needs no rest.
class CareCooldown extends Notifier<DateTime?> {
  @override
  DateTime? build() => null;

  void rest(Duration length) => state = ref.read(speakerCareClockProvider)().add(length);

  /// What is left of the rest at [now], or null when there is none.
  Duration? leftAt(DateTime now) {
    final until = state;
    if (until == null || !until.isAfter(now)) return null;
    return until.difference(now);
  }
}

final speakerCareCooldownProvider = NotifierProvider<CareCooldown, DateTime?>(CareCooldown.new);

/// "Last cleaned today" … "Last cleaned 12 Oct", and the Auto check score.
String careSummary(CareRecords records, DateTime now) {
  final cleaned = records.lastCleaned;
  final cleanedText = cleaned == null ? 'Not cleaned yet' : 'Last cleaned ${_dayLabel(cleaned, now)}';
  final score = records.score;
  final scoreText = score == null ? 'No Auto check yet' : 'Auto check score $score';
  return '$cleanedText · $scoreText';
}

const List<String> _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _dayLabel(DateTime time, DateTime now) {
  final local = time.toLocal();
  final today = now.toLocal();
  final days = DateTime(today.year, today.month, today.day).difference(DateTime(local.year, local.month, local.day)).inDays;
  if (days <= 0) return 'today';
  if (days == 1) return 'yesterday';
  if (days < 7) return '$days days ago';
  final date = '${local.day} ${_months[local.month - 1]}';
  return local.year == today.year ? date : '$date ${local.year}';
}

/// "0:42", "2:05".
String formatCareTime(Duration time) {
  final seconds = (time.inMilliseconds / 1000).ceil();
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

// Running a program.

enum CareRunPhase {
  /// Waiting for headphones (the headphone test) or for start.
  waiting,
  running,

  /// The app went to the background, or a call took the audio.
  paused,
  done,
  stopped,

  /// The sound couldn't play.
  failed,
}

/// One run of a [CareProgram]: plays its steps in order, raises the volume for a clean and puts
/// it back, keeps the screen awake while it runs, and pauses when the app is hidden or the audio
/// is taken. [onEnded] is called once, when it is done or stopped.
class CareRunner extends ChangeNotifier {
  CareRunner({
    required this.program,
    required SpeakerCarePort port,
    required PlayerSystemPort system,
    this.onEnded,
    this.tick = const Duration(milliseconds: 100),
  })  : _port = port,
        _system = system;

  final CareProgram program;
  final SpeakerCarePort _port;
  final PlayerSystemPort _system;
  final void Function(CareRunner run)? onEnded;
  final Duration tick;

  CareRunPhase _phase = CareRunPhase.waiting;
  int _step = 0;
  Duration _stepElapsed = Duration.zero;
  Duration _played = Duration.zero;
  int _generation = 0;
  Timer? _ticker;
  Completer<bool>? _rest;
  double? _savedVolume;
  bool _disposed = false;
  StreamSubscription<void>? _interruptions;
  StreamSubscription<CareRoute>? _routes;
  AppLifecycleListener? _lifecycle;

  CareRunPhase get phase => _phase;
  bool get ended => _phase == CareRunPhase.done || _phase == CareRunPhase.stopped || _phase == CareRunPhase.failed;

  /// How long sound has played, for the speaker's rest after a clean.
  Duration get played => _played;

  Duration get elapsed {
    var total = _stepElapsed;
    for (final step in program.steps.take(_step)) {
      total += step.length;
    }
    return total > program.duration ? program.duration : total;
  }

  Duration get remaining => program.duration - elapsed;

  double get progress =>
      _phase == CareRunPhase.done ? 1 : elapsed.inMilliseconds / program.duration.inMilliseconds;

  /// The one line under the ring.
  String get line => switch (_phase) {
        CareRunPhase.waiting => program.needsHeadphones ? 'Connect headphones to start' : 'Starting',
        CareRunPhase.running => program.steps[_step.clamp(0, program.steps.length - 1)].label,
        CareRunPhase.paused => 'Paused',
        CareRunPhase.done => 'Done',
        CareRunPhase.stopped => 'Stopped',
        CareRunPhase.failed => "Couldn't play the sound",
      };

  Future<void> start() async {
    if (_phase != CareRunPhase.waiting) return;
    _interruptions = _port.interruptions.listen((_) => pause());
    if (program.needsHeadphones) {
      _routes = _port.routeChanges.listen((route) {
        if (!route.headphones) pause();
      });
    }
    _lifecycle = AppLifecycleListener(onHide: pause);
    await _begin();
  }

  Future<void> pause() async {
    if (_phase != CareRunPhase.running) return;
    _halt();
    _set(CareRunPhase.paused);
    await _port.stop();
    await _release();
  }

  Future<void> resume() async {
    if (_phase != CareRunPhase.paused) return;
    await _begin();
  }

  Future<void> stop() async {
    if (ended) return;
    _halt();
    await _port.stop();
    await _end(CareRunPhase.stopped);
  }

  Future<void> _begin() async {
    _set(CareRunPhase.running);
    final generation = _generation;
    await _port.keepAwake(true);
    if (program.cleans) {
      final saved = await _system.systemVolume();
      // Paused or stopped meanwhile: the volume stays as it is.
      if (generation != _generation) return;
      _savedVolume = saved;
      await _system.setSystemVolume(CareLimits.cleaningVolume);
    }
    if (generation != _generation || _phase != CareRunPhase.running) return;
    unawaited(_run(generation));
  }

  Future<void> _run(int generation) async {
    final steps = program.steps;
    while (_step < steps.length) {
      final step = steps[_step];
      _startTicker(step);
      final bool played;
      if (step.sound case final sound?) {
        played = await _port.play(sound, route: program.output, offset: _stepElapsed);
      } else {
        played = await (_rest = Completer<bool>()).future;
      }
      if (generation != _generation) return;
      if (!played) {
        _halt();
        await _end(CareRunPhase.failed);
        return;
      }
      _step++;
      _stepElapsed = Duration.zero;
    }
    _halt();
    await _end(CareRunPhase.done);
  }

  void _startTicker(CareStep step) {
    _ticker?.cancel();
    if (_stepElapsed >= step.length && step.sound == null) {
      _finishRest(true);
      return;
    }
    _ticker = Timer.periodic(tick, (_) {
      if (_stepElapsed >= step.length) return;
      _stepElapsed += tick;
      if (step.sound != null) _played += tick;
      if (_stepElapsed >= step.length) {
        _stepElapsed = step.length;
        if (step.sound == null) _finishRest(true);
      }
      _notify();
    });
  }

  void _finishRest(bool value) {
    final rest = _rest;
    _rest = null;
    if (rest != null && !rest.isCompleted) rest.complete(value);
  }

  /// Stops the clock and lets a waiting step return without going on.
  void _halt() {
    _generation++;
    _ticker?.cancel();
    _ticker = null;
    _finishRest(false);
  }

  Future<void> _release() async {
    await _port.keepAwake(false);
    final saved = _savedVolume;
    _savedVolume = null;
    if (saved != null) await _system.setSystemVolume(saved);
  }

  Future<void> _end(CareRunPhase phase) async {
    _set(phase);
    unawaited(_interruptions?.cancel());
    unawaited(_routes?.cancel());
    _interruptions = null;
    _routes = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    onEnded?.call(this);
    await _release();
    await _port.release();
  }

  void _set(CareRunPhase phase) {
    _phase = phase;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (!ended) unawaited(stop());
    _disposed = true;
    super.dispose();
  }
}
