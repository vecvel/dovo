// OWNER: AIS-08
//
// AiFailure: the sealed typed failures of a send (AI_STUDIO_PLAN §3.5, §3.9). Messages are fixed
// text: a failure never carries a body, a key, a prompt or caption text (rule 30).

/// The kind of an [AiFailure], for copy, counters and logs.
enum AiFailureKind {
  /// No connection could be made; nothing was sent.
  offline,

  /// A timeout (connect, first byte or total).
  timeout,

  /// The connection dropped after it was made.
  connectionLost,

  /// No key is stored for the provider.
  keyMissing,

  /// The provider refused the key (401/403).
  keyInvalid,

  /// Quota or credit used up.
  quotaExceeded,

  /// The provider is limiting requests.
  rateLimited,

  /// The model is not available for this key.
  modelUnavailable,

  /// The request is too large (413, context length).
  requestTooLarge,

  /// The provider's safety filter declined the request.
  contentBlocked,

  /// The reply was cut off by the output cap.
  truncated,

  /// The reply could not be read.
  malformedResponse,

  /// Any other provider error, by HTTP status (including a refused redirect).
  providerError,

  /// The user cancelled.
  cancelled,

  /// A host outside the D-66 allow-list (a bug).
  hostNotAllowed,

  /// A body whose hash the consent does not carry (a bug).
  notConsented,
}

/// A typed failure of a provider call (§3.5).
sealed class AiFailure implements Exception {
  const AiFailure();

  /// No connection; nothing was sent.
  const factory AiFailure.offline() = AiOffline;

  /// A timeout in [phase].
  const factory AiFailure.timeout(TimeoutPhase phase) = AiTimeout;

  /// The connection dropped; [maybeReceived] when the body may have reached the provider.
  const factory AiFailure.connectionLost({required bool maybeReceived}) = AiConnectionLost;

  /// No key stored.
  const factory AiFailure.keyMissing() = AiKeyMissing;

  /// Key refused.
  const factory AiFailure.keyInvalid() = AiKeyInvalid;

  /// Quota or credit used up.
  const factory AiFailure.quotaExceeded() = AiQuotaExceeded;

  /// Rate limited; [retryAfter] when the provider said how long to wait.
  const factory AiFailure.rateLimited({Duration? retryAfter}) = AiRateLimited;

  /// Model not available.
  const factory AiFailure.modelUnavailable() = AiModelUnavailable;

  /// Request too large.
  const factory AiFailure.requestTooLarge() = AiRequestTooLarge;

  /// Declined by the safety filter.
  const factory AiFailure.contentBlocked() = AiContentBlocked;

  /// Cut off by the output cap.
  const factory AiFailure.truncated() = AiTruncated;

  /// Unreadable reply.
  const factory AiFailure.malformedResponse() = AiMalformedResponse;

  /// Other provider error with HTTP [status].
  const factory AiFailure.providerError(int status) = AiProviderError;

  /// Cancelled by the user.
  const factory AiFailure.cancelled() = AiCancelled;

  /// Host outside the allow-list (a bug).
  const factory AiFailure.hostNotAllowed() = AiHostNotAllowed;

  /// Body hash not in the consent (a bug).
  const factory AiFailure.notConsented() = AiNotConsented;

  /// The kind.
  AiFailureKind get kind;

  /// Whether the transport may retry the identical bytes after this failure (D-48).
  bool get retryable => switch (kind) {
        AiFailureKind.offline || AiFailureKind.timeout || AiFailureKind.connectionLost => true,
        _ => false,
      };

  @override
  String toString() => 'AiFailure.${kind.name}';
}

/// Which deadline a [AiTimeout] missed (D-48: connect 15 s, first byte 90 s, total 180 s).
enum TimeoutPhase {
  /// Opening the connection.
  connect,

  /// Waiting for the response headers.
  firstByte,

  /// The whole request.
  total,
}

/// See [AiFailure.offline].
final class AiOffline extends AiFailure {
  /// Creates the failure.
  const AiOffline();
  @override
  AiFailureKind get kind => AiFailureKind.offline;
}

/// See [AiFailure.timeout].
final class AiTimeout extends AiFailure {
  /// Creates the failure.
  const AiTimeout(this.phase);

  /// The missed deadline.
  final TimeoutPhase phase;
  @override
  AiFailureKind get kind => AiFailureKind.timeout;
  @override
  String toString() => 'AiFailure.timeout(${phase.name})';
}

/// See [AiFailure.connectionLost].
final class AiConnectionLost extends AiFailure {
  /// Creates the failure.
  const AiConnectionLost({required this.maybeReceived});

  /// Whether the provider may have received the request.
  final bool maybeReceived;
  @override
  AiFailureKind get kind => AiFailureKind.connectionLost;
  @override
  String toString() => 'AiFailure.connectionLost(maybeReceived: $maybeReceived)';
}

/// See [AiFailure.keyMissing].
final class AiKeyMissing extends AiFailure {
  /// Creates the failure.
  const AiKeyMissing();
  @override
  AiFailureKind get kind => AiFailureKind.keyMissing;
}

/// See [AiFailure.keyInvalid].
final class AiKeyInvalid extends AiFailure {
  /// Creates the failure.
  const AiKeyInvalid();
  @override
  AiFailureKind get kind => AiFailureKind.keyInvalid;
}

/// See [AiFailure.quotaExceeded].
final class AiQuotaExceeded extends AiFailure {
  /// Creates the failure.
  const AiQuotaExceeded();
  @override
  AiFailureKind get kind => AiFailureKind.quotaExceeded;
}

/// See [AiFailure.rateLimited].
final class AiRateLimited extends AiFailure {
  /// Creates the failure.
  const AiRateLimited({this.retryAfter});

  /// How long the provider asked to wait, if it said.
  final Duration? retryAfter;
  @override
  AiFailureKind get kind => AiFailureKind.rateLimited;
  @override
  String toString() => 'AiFailure.rateLimited(retryAfter: ${retryAfter?.inSeconds}s)';
}

/// See [AiFailure.modelUnavailable].
final class AiModelUnavailable extends AiFailure {
  /// Creates the failure.
  const AiModelUnavailable();
  @override
  AiFailureKind get kind => AiFailureKind.modelUnavailable;
}

/// See [AiFailure.requestTooLarge].
final class AiRequestTooLarge extends AiFailure {
  /// Creates the failure.
  const AiRequestTooLarge();
  @override
  AiFailureKind get kind => AiFailureKind.requestTooLarge;
}

/// See [AiFailure.contentBlocked].
final class AiContentBlocked extends AiFailure {
  /// Creates the failure.
  const AiContentBlocked();
  @override
  AiFailureKind get kind => AiFailureKind.contentBlocked;
}

/// See [AiFailure.truncated].
final class AiTruncated extends AiFailure {
  /// Creates the failure.
  const AiTruncated();
  @override
  AiFailureKind get kind => AiFailureKind.truncated;
}

/// See [AiFailure.malformedResponse].
final class AiMalformedResponse extends AiFailure {
  /// Creates the failure.
  const AiMalformedResponse();
  @override
  AiFailureKind get kind => AiFailureKind.malformedResponse;
}

/// See [AiFailure.providerError].
final class AiProviderError extends AiFailure {
  /// Creates the failure.
  const AiProviderError(this.status);

  /// The HTTP status (3xx for a refused redirect).
  final int status;
  @override
  AiFailureKind get kind => AiFailureKind.providerError;
  @override
  String toString() => 'AiFailure.providerError($status)';
}

/// See [AiFailure.cancelled].
final class AiCancelled extends AiFailure {
  /// Creates the failure.
  const AiCancelled();
  @override
  AiFailureKind get kind => AiFailureKind.cancelled;
}

/// See [AiFailure.hostNotAllowed].
final class AiHostNotAllowed extends AiFailure {
  /// Creates the failure.
  const AiHostNotAllowed();
  @override
  AiFailureKind get kind => AiFailureKind.hostNotAllowed;
}

/// See [AiFailure.notConsented].
final class AiNotConsented extends AiFailure {
  /// Creates the failure.
  const AiNotConsented();
  @override
  AiFailureKind get kind => AiFailureKind.notConsented;
}
