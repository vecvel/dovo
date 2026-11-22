// OWNER: AIS-08
//
// RetryPolicy (D-48): retryable statuses, 2 s and 4 s backoff with ±25 % jitter, Retry-After forms.

import 'dart:io';
import 'dart:math';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

void main() {
  installNoNetwork();
  const policy = RetryPolicy();

  test('D-48 defaults', () {
    expect(policy.maxRetries, 2);
    expect(policy.maxRetryAfter, const Duration(seconds: 60));
    for (final s in [408, 429, 500, 502, 503, 504, 529]) {
      expect(policy.isRetryableStatus(s), isTrue, reason: '$s');
    }
    for (final s in [200, 400, 401, 402, 403, 404, 409, 413, 422, 501]) {
      expect(policy.isRetryableStatus(s), isFalse, reason: '$s');
    }
    expect(RetryPolicy.none.maxRetries, 0);
  });

  test('backoff is 2 s then 4 s within ±25 %, and jitter varies', () {
    final random = Random(1);
    final firsts = <Duration>{};
    for (var i = 0; i < 200; i++) {
      final a = policy.backoffFor(1, random);
      final b = policy.backoffFor(2, random);
      expect(a.inMilliseconds, inInclusiveRange(1500, 2500));
      expect(b.inMilliseconds, inInclusiveRange(3000, 5000));
      expect(policy.backoffFor(5, random).inMilliseconds, inInclusiveRange(3000, 5000));
      firsts.add(a);
    }
    expect(firsts.length, greaterThan(50));
  });

  test('Retry-After: seconds, fractional seconds, HTTP date, junk', () {
    final now = DateTime.utc(2026, 3, 1, 12);
    expect(RetryPolicy.parseRetryAfter('12', now), const Duration(seconds: 12));
    expect(RetryPolicy.parseRetryAfter(' 0 ', now), Duration.zero);
    expect(RetryPolicy.parseRetryAfter('1.5', now), const Duration(milliseconds: 1500));
    expect(RetryPolicy.parseRetryAfter(HttpDate.format(now.add(const Duration(seconds: 45))), now), const Duration(seconds: 45));
    expect(RetryPolicy.parseRetryAfter(HttpDate.format(now.subtract(const Duration(seconds: 5))), now), Duration.zero);
    expect(RetryPolicy.parseRetryAfter('-3', now), isNull);
    expect(RetryPolicy.parseRetryAfter('soon', now), isNull);
    expect(RetryPolicy.parseRetryAfter('', now), isNull);
    expect(RetryPolicy.parseRetryAfter(null, now), isNull);
  });
}
