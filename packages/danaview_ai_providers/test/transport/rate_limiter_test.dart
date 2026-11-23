// OWNER: AIS-08
//
// RateLimiter (D-48): concurrency 2 (1 after a 429), 20 starts per rolling minute, first come first
// served (fairness), cancellation while waiting.

import 'dart:async';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  installNoNetwork();

  test('at most maxConcurrent leases at once; releases admit the next waiter', () async {
    final limiter = RateLimiter(clock: FakeTransportClock());
    final granted = <int>[];
    final leases = <int, RateLease>{};
    for (var i = 0; i < 5; i++) {
      unawaited(limiter.acquire().then((l) {
        granted.add(i);
        leases[i] = l;
      }));
    }
    await _settle();
    expect(granted, [0, 1]);
    expect(limiter.inFlight, 2);
    expect(limiter.waiting, 3);
    leases[0]!.release();
    leases[0]!.release(); // a second release does nothing
    await _settle();
    expect(granted, [0, 1, 2]);
    expect(limiter.inFlight, 2);
  });

  test('fairness: waiters from two jobs are served strictly in arrival order', () async {
    final limiter = RateLimiter(maxConcurrent: 1, clock: FakeTransportClock());
    final order = <String>[];
    final arrivals = ['A1', 'B1', 'A2', 'A3', 'B2', 'A4', 'B3'];
    final futures = [
      for (final name in arrivals)
        limiter.acquire().then((lease) async {
          order.add(name);
          await _settle();
          lease.release();
        }),
    ];
    await Future.wait(futures);
    expect(order, arrivals);
  });

  test('fairness: a job that queues many requests cannot starve a later one beyond its turn', () async {
    final limiter = RateLimiter(maxConcurrent: 2, clock: FakeTransportClock());
    final order = <String>[];
    final held = <RateLease>[];
    final a = [
      for (var i = 0; i < 6; i++)
        limiter.acquire().then((l) {
          order.add('A$i');
          held.add(l);
        }),
    ];
    final b = limiter.acquire().then((l) {
      order.add('B0');
      held.add(l);
    });
    await _settle();
    // Release one at a time; B0 must come right after the six A requests that arrived before it.
    while (held.isNotEmpty || limiter.waiting > 0) {
      if (held.isNotEmpty) held.removeAt(0).release();
      await _settle();
    }
    await Future.wait([...a, b]);
    expect(order, ['A0', 'A1', 'A2', 'A3', 'A4', 'A5', 'B0']);
  });

  test('after a 429 only one request is in flight; resetJob restores two', () async {
    final limiter = RateLimiter(clock: FakeTransportClock());
    limiter.noteRateLimited();
    final granted = <int>[];
    final leases = <RateLease>[];
    for (var i = 0; i < 3; i++) {
      unawaited(limiter.acquire().then((l) {
        granted.add(i);
        leases.add(l);
      }));
    }
    await _settle();
    expect(granted, [0]);
    limiter.resetJob();
    await _settle();
    expect(granted, [0, 1]);
    expect(limiter.concurrency, 2);
  });

  test('a soft cap of 20 starts per rolling minute', () async {
    final clock = FakeTransportClock();
    final limiter = RateLimiter(maxConcurrent: 100, clock: clock);
    var granted = 0;
    for (var i = 0; i < 25; i++) {
      unawaited(limiter.acquire().then((l) {
        granted++;
        l.release();
      }));
      clock.advance(const Duration(seconds: 1));
    }
    await _settle();
    expect(granted, 20);
    // The first start was at t=0; the 21st may start at t=60 s.
    clock.advance(const Duration(seconds: 34)); // now t=59
    await _settle();
    expect(granted, 20);
    clock.advance(const Duration(seconds: 1)); // t=60
    await _settle();
    expect(granted, 21);
    clock.advance(const Duration(seconds: 4));
    await _settle();
    expect(granted, 25);
  });

  test('cancel while waiting removes the waiter and fails with cancelled', () async {
    final limiter = RateLimiter(maxConcurrent: 1, clock: FakeTransportClock());
    final first = await limiter.acquire();
    final cancel = CancelToken();
    final waiting = limiter.acquire(cancel: cancel);
    final next = limiter.acquire();
    await _settle();
    cancel.cancel();
    await expectLater(waiting, throwsA(isA<AiCancelled>()));
    first.release();
    final lease = await next;
    expect(limiter.waiting, 0);
    lease.release();
    await expectLater(limiter.acquire(cancel: CancelToken()..cancel()), throwsA(isA<AiCancelled>()));
  });
}
