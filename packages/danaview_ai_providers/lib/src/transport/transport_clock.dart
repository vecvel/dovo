// OWNER: AIS-08
//
// TransportClock: the time source of the transport, the retry policy and the rate limiter, so tests
// drive timeouts, backoff and Retry-After with a fake clock (AI_STUDIO_PLAN §3.10).

import 'dart:async';

/// A cancellable one-shot timer from a [TransportClock].
abstract interface class TransportTimer {
  /// Stops the timer; its callback never runs afterwards.
  void cancel();
}

/// Time for the transport layer.
abstract interface class TransportClock {
  /// The current time.
  DateTime now();

  /// Runs [onFire] once after [duration].
  TransportTimer timer(Duration duration, void Function() onFire);
}

/// Waits [duration] on [clock].
Future<void> clockDelay(TransportClock clock, Duration duration) {
  if (duration <= Duration.zero) return Future<void>.value();
  final done = Completer<void>();
  clock.timer(duration, done.complete);
  return done.future;
}

/// The wall clock and `dart:async` timers.
final class SystemTransportClock implements TransportClock {
  /// Creates the system clock.
  const SystemTransportClock();

  @override
  DateTime now() => DateTime.now();

  @override
  TransportTimer timer(Duration duration, void Function() onFire) => _SystemTimer(Timer(duration, onFire));
}

final class _SystemTimer implements TransportTimer {
  _SystemTimer(this._timer);
  final Timer _timer;
  @override
  void cancel() => _timer.cancel();
}
