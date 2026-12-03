// OWNER: AIS-08
//
// CancelToken: cooperative cancellation of a send, including mid-flight (AI_STUDIO_PLAN §3.5).

import 'dart:async';

/// Cancels the sends it is passed to. Once cancelled it stays cancelled.
final class CancelToken {
  final Completer<void> _cancelled = Completer<void>();

  /// Whether [cancel] has run.
  bool get isCancelled => _cancelled.isCompleted;

  /// Completes when [cancel] runs.
  Future<void> get whenCancelled => _cancelled.future;

  /// Cancels: waits end, in-flight requests are aborted, and the send fails as `cancelled`.
  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  @override
  String toString() => 'CancelToken(cancelled: $isCancelled)';
}
