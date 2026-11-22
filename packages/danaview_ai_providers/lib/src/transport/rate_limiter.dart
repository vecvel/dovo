// OWNER: AIS-08
//
// RateLimiter: per-provider request pacing (AI_STUDIO_PLAN D-48, §3.5): at most 2 requests in flight
// (1 after any 429 in the job) and a soft cap of 20 request starts per rolling minute. Waiters are
// served strictly first come, first served, so one batch or job can never starve another.

import 'dart:async';
import 'dart:collection';

import '../contracts/ai_failure.dart';
import 'cancel_token.dart';
import 'transport_clock.dart';

/// A granted slot; [release] it when the request ends (success or failure).
abstract interface class RateLease {
  /// Frees the slot. Calling it again does nothing.
  void release();
}

/// Paces the requests to one provider.
final class RateLimiter {
  /// Creates a limiter.
  RateLimiter({
    this.maxConcurrent = 2,
    this.requestsPerMinute = 20,
    this.window = const Duration(minutes: 1),
    TransportClock clock = const SystemTransportClock(),
  })  : _clock = clock,
        _concurrent = maxConcurrent,
        assert(maxConcurrent > 0),
        assert(requestsPerMinute > 0);

  /// Requests in flight before any 429.
  final int maxConcurrent;

  /// Request starts per [window].
  final int requestsPerMinute;

  /// The rolling window of [requestsPerMinute].
  final Duration window;

  final TransportClock _clock;
  int _concurrent;
  int _inFlight = 0;
  final Queue<_Waiter> _queue = Queue();
  final Queue<DateTime> _starts = Queue();
  TransportTimer? _windowTimer;

  /// The current concurrency cap (drops to 1 after a 429).
  int get concurrency => _concurrent;

  /// Requests in flight now.
  int get inFlight => _inFlight;

  /// Requests waiting for a slot.
  int get waiting => _queue.length;

  /// Lowers the concurrency to 1 for the rest of the job (D-48: after any 429).
  void noteRateLimited() => _concurrent = 1;

  /// Restores the concurrency for a new job.
  void resetJob() {
    _concurrent = maxConcurrent;
    _pump();
  }

  /// Waits for a slot, first come first served. Throws [AiCancelled] when [cancel] fires first.
  Future<RateLease> acquire({CancelToken? cancel}) {
    if (cancel != null && cancel.isCancelled) return Future.error(const AiCancelled());
    final waiter = _Waiter();
    _queue.add(waiter);
    if (cancel != null) {
      unawaited(cancel.whenCancelled.then((_) {
        if (_queue.remove(waiter)) {
          waiter.completer.completeError(const AiCancelled());
          _pump();
        }
      }));
    }
    _pump();
    return waiter.completer.future;
  }

  void _pump() {
    final now = _clock.now();
    while (_starts.isNotEmpty && !now.isBefore(_starts.first.add(window))) {
      _starts.removeFirst();
    }
    while (_queue.isNotEmpty && _inFlight < _concurrent) {
      if (_starts.length >= requestsPerMinute) {
        _scheduleWindow(_starts.first.add(window).difference(now));
        return;
      }
      final w = _queue.removeFirst();
      _inFlight++;
      _starts.add(now);
      w.completer.complete(_Lease(this));
    }
  }

  void _scheduleWindow(Duration wait) {
    if (_windowTimer != null) return;
    _windowTimer = _clock.timer(wait, () {
      _windowTimer = null;
      _pump();
    });
  }

  void _release() {
    _inFlight--;
    _pump();
  }

  @override
  String toString() => 'RateLimiter(inFlight: $_inFlight/$_concurrent, waiting: ${_queue.length})';
}

final class _Waiter {
  final Completer<RateLease> completer = Completer();
}

final class _Lease implements RateLease {
  _Lease(this._limiter);
  final RateLimiter _limiter;
  bool _released = false;

  @override
  void release() {
    if (_released) return;
    _released = true;
    _limiter._release();
  }
}
