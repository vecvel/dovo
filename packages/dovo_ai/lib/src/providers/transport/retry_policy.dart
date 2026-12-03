// OWNER: AIS-08
//
// RetryPolicy: retries of identical bytes with backoff (AI_STUDIO_PLAN D-48, D-51, §3.5). At most 2
// retries on connection errors, timeouts, 408, 429, 500, 502, 503, 504 (and Anthropic's 529
// "overloaded", AIS-10); backoff 2 s then 4 s with ±25 % jitter; `Retry-After` honoured up to 60 s,
// and a longer one fails the request as rateLimited. Never a retry on any other 4xx.

import 'dart:io' show HttpDate, HttpException;
import 'dart:math';

/// When and how long to wait before resending the same bytes.
final class RetryPolicy {
  /// Creates a policy; the defaults are D-48's.
  const RetryPolicy({
    this.maxRetries = 2,
    this.backoff = const [Duration(seconds: 2), Duration(seconds: 4)],
    this.jitter = 0.25,
    this.maxRetryAfter = const Duration(seconds: 60),
    this.retryableStatuses = defaultRetryableStatuses,
  })  : assert(maxRetries >= 0),
        assert(jitter >= 0 && jitter < 1);

  /// No retries (key tests).
  static const RetryPolicy none = RetryPolicy(maxRetries: 0);

  /// The statuses D-48 retries, plus 529 (Anthropic overloaded, AIS-10).
  static const Set<int> defaultRetryableStatuses = {408, 429, 500, 502, 503, 504, 529};

  /// Retries after the first attempt.
  final int maxRetries;

  /// Base waits before retry 1, 2, … (the last repeats).
  final List<Duration> backoff;

  /// The ± fraction of random jitter on [backoff].
  final double jitter;

  /// The longest `Retry-After` that is waited out; a longer one fails as rateLimited.
  final Duration maxRetryAfter;

  /// HTTP statuses that are retried.
  final Set<int> retryableStatuses;

  /// Whether [status] may be retried.
  bool isRetryableStatus(int status) => retryableStatuses.contains(status);

  /// The wait before retry number [retry] (1-based), with jitter from [random].
  Duration backoffFor(int retry, Random random) {
    if (backoff.isEmpty) return Duration.zero;
    final base = backoff[min(retry - 1, backoff.length - 1)];
    final factor = 1 + jitter * (random.nextDouble() * 2 - 1);
    return Duration(microseconds: (base.inMicroseconds * factor).round());
  }

  /// The wait a `Retry-After` header asks for: delta-seconds or an HTTP date relative to [now].
  /// Null when absent or unreadable; never negative.
  static Duration? parseRetryAfter(String? value, DateTime now) {
    if (value == null) return null;
    final v = value.trim();
    if (v.isEmpty) return null;
    final seconds = int.tryParse(v);
    if (seconds != null) return seconds < 0 ? null : Duration(seconds: seconds);
    final secondsD = double.tryParse(v);
    if (secondsD != null) return secondsD < 0 ? null : Duration(milliseconds: (secondsD * 1000).round());
    try {
      final at = HttpDate.parse(v);
      final d = at.difference(now.toUtc());
      return d.isNegative ? Duration.zero : d;
    } on FormatException {
      return null;
    } on HttpException {
      return null;
    }
  }

  @override
  String toString() => 'RetryPolicy(maxRetries: $maxRetries)';
}
