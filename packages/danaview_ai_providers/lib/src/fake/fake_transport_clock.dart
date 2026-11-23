// OWNER: AIS-08
//
// FakeTransportClock: a manual clock for transport, retry and rate-limiter tests (AI_STUDIO_PLAN
// §3.10). Deadline timers fire only when the test advances time; retry sleeps advance the clock
// themselves (or wait for the test when `instantSleeps` is false) and are recorded.

import 'dart:async';

import '../transport/transport_clock.dart';

/// A pending timer of a [FakeTransportClock].
final class FakeTimer implements TransportTimer {
  FakeTimer._(this.clock, this.duration, this.due, this._onFire);

  /// The owning clock.
  final FakeTransportClock clock;

  /// The duration it was created with.
  final Duration duration;

  /// When it fires.
  final DateTime due;
  final void Function() _onFire;
  bool _active = true;

  /// Whether it has neither fired nor been cancelled.
  bool get isActive => _active;

  @override
  void cancel() {
    _active = false;
    clock._timers.remove(this);
  }
}

/// A clock that moves only when told to.
final class FakeTransportClock implements TransportClock {
  /// Starts at [start] (default 2026-01-01 UTC). When [instantSleeps], `sleep` advances the clock
  /// by its duration and completes at once.
  FakeTransportClock({DateTime? start, this.instantSleeps = true}) : _now = start ?? DateTime.utc(2026);

  /// Whether sleeps complete at once (advancing the clock).
  final bool instantSleeps;
  DateTime _now;
  final List<FakeTimer> _timers = [];

  /// Every duration passed to [sleep], in order.
  final List<Duration> sleeps = [];

  /// Every duration passed to [timer], in order.
  final List<Duration> timersCreated = [];

  @override
  DateTime now() => _now;

  /// Timers that have not fired or been cancelled.
  List<FakeTimer> get pending => List.unmodifiable(_timers);

  @override
  TransportTimer timer(Duration duration, void Function() onFire) {
    timersCreated.add(duration);
    final t = FakeTimer._(this, duration, _now.add(duration < Duration.zero ? Duration.zero : duration), onFire);
    _timers.add(t);
    return t;
  }

  @override
  Future<void> sleep(Duration duration) {
    sleeps.add(duration);
    if (instantSleeps) {
      advance(duration);
      return Future<void>.value();
    }
    final done = Completer<void>();
    timer(duration, done.complete);
    return done.future;
  }

  /// Moves time forward by [by], firing due timers in order.
  void advance(Duration by) {
    final target = _now.add(by);
    while (true) {
      final due = _timers.where((t) => !t.due.isAfter(target)).toList()..sort((a, b) => a.due.compareTo(b.due));
      if (due.isEmpty) break;
      final t = due.first;
      _timers.remove(t);
      if (t.due.isAfter(_now)) _now = t.due;
      t._active = false;
      t._onFire();
    }
    _now = target;
  }

  /// Advances by [by] in steps of [step], letting microtasks and I/O callbacks run between steps.
  Future<void> elapse(Duration by, {Duration step = const Duration(seconds: 1)}) async {
    var left = by;
    while (left > Duration.zero) {
      final s = left < step ? left : step;
      advance(s);
      left -= s;
      await Future<void>.delayed(Duration.zero);
    }
  }
}
