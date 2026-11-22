// OWNER: AIS-08
//
// HttpTransport: the only HttpClient construction site of the AI packages (AI_STUDIO_PLAN D-47,
// §3.5, rule 14). Before any socket opens it checks the D-66 allow-list and that the body's SHA-256
// is in the consent ticket; the key goes in one header only; redirects are errors; timeouts, retries
// of identical bytes, rate limits and cancellation are applied here. Logs carry counts, statuses
// and failure kinds only, never a URL, header, body or key (rule 15, rule 30).

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../consent/provider_probe_consent.dart';
import '../consent/send_ticket.dart';
import '../contracts/ai_failure.dart';
import '../contracts/api_key.dart';
import '../contracts/llm_request.dart';
import '../contracts/provider_id.dart';
import 'cancel_token.dart';
import 'host_allow_list.dart';
import 'rate_limiter.dart';
import 'retry_policy.dart';
import 'transport_clock.dart';

/// D-48 deadlines for one HTTP attempt.
final class TransportTimeouts {
  /// Creates deadlines.
  const TransportTimeouts({required this.connect, required this.firstByte, required this.total});

  /// Sends: connect 15 s, first byte 90 s, total 180 s (D-48).
  static const TransportTimeouts send =
      TransportTimeouts(connect: Duration(seconds: 15), firstByte: Duration(seconds: 90), total: Duration(seconds: 180));

  /// Key tests and model lists: 15 s in total (D-48).
  static const TransportTimeouts probe =
      TransportTimeouts(connect: Duration(seconds: 15), firstByte: Duration(seconds: 15), total: Duration(seconds: 15));

  /// Until the connection is open.
  final Duration connect;

  /// From the end of the request until the response headers.
  final Duration firstByte;

  /// The whole attempt, body included.
  final Duration total;
}

/// The final HTTP response of a send or probe: a 2xx, a status that is not retried, or a retryable
/// status after the retries ran out. Adapters map non-2xx bodies to an [AiFailure].
final class TransportResponse {
  /// Creates a response.
  TransportResponse({required this.statusCode, required Map<String, String> headers, required Uint8List body, required this.attempts})
      : headers = Map.unmodifiable(headers),
        body = body.asUnmodifiableView();

  /// The HTTP status.
  final int statusCode;

  /// Lower-case header names; repeated headers joined with `, `.
  final Map<String, String> headers;

  /// The (decompressed) body.
  final Uint8List body;

  /// Attempts made (1 + retries).
  final int attempts;

  /// Whether the status is 2xx.
  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  /// The status-only mapping adapters fall back to when the body says nothing more specific:
  /// 401/403 key invalid, 402 quota, 404 model unavailable, 413 too large, 429 rate limited (with
  /// `Retry-After`), anything else a provider error.
  AiFailure statusFailure(DateTime now) => switch (statusCode) {
        401 || 403 => const AiKeyInvalid(),
        402 => const AiQuotaExceeded(),
        404 => const AiModelUnavailable(),
        413 => const AiRequestTooLarge(),
        429 => AiRateLimited(retryAfter: RetryPolicy.parseRetryAfter(headers['retry-after'], now)),
        _ => AiProviderError(statusCode),
      };

  /// Never shows the body (rule 30).
  @override
  String toString() => 'TransportResponse($statusCode, ${body.length} bytes, attempts: $attempts)';
}

/// What happened, for diagnostics. Carries no URL, header, body or key.
enum TransportEventKind {
  /// An attempt is about to connect.
  attempt,

  /// An HTTP response arrived.
  response,

  /// A retry is scheduled after [TransportLogEvent.wait].
  retry,

  /// The request failed with [TransportLogEvent.failure].
  failure,

  /// A request was refused before connecting (host or hash).
  refused,
}

/// One transport diagnostic event.
final class TransportLogEvent {
  /// Creates an event.
  const TransportLogEvent({required this.provider, required this.kind, required this.attempt, this.status, this.wait, this.failure});

  /// The provider.
  final AiProviderId provider;

  /// What happened.
  final TransportEventKind kind;

  /// The attempt number (1-based).
  final int attempt;

  /// HTTP status, for responses.
  final int? status;

  /// Wait before a retry.
  final Duration? wait;

  /// Failure kind, for failures and refusals.
  final AiFailureKind? failure;

  @override
  String toString() => 'ai.transport ${provider.name} ${kind.name} attempt=$attempt'
      '${status == null ? '' : ' status=$status'}${wait == null ? '' : ' waitMs=${wait!.inMilliseconds}'}'
      '${failure == null ? '' : ' failure=${failure!.name}'}';
}

/// Receives [TransportLogEvent]s.
typedef TransportLogSink = void Function(TransportLogEvent event);

/// HTTPS to one provider for one job (D-47: one `HttpClient` per job, closed afterwards).
final class HttpTransport {
  /// Creates a transport for [provider]. [allowList] defaults to the five hosts without loopback;
  /// the app passes `HostAllowList.fromEnvironment(allowLoopback: !kReleaseMode)`.
  HttpTransport({
    required this.provider,
    HostAllowList? allowList,
    this.timeouts = TransportTimeouts.send,
    this.probeTimeouts = TransportTimeouts.probe,
    this.retryPolicy = const RetryPolicy(),
    this.rateLimiter,
    TransportClock clock = const SystemTransportClock(),
    Random? random,
    this.userAgent = 'Danaview/1.0.0',
    TransportLogSink? log,
    this.maxResponseBytes = 32 * 1024 * 1024,
  })  : allowList = allowList ?? HostAllowList(),
        _clock = clock,
        _random = random ?? Random(),
        _log = log;

  /// The provider this transport may contact (its key goes nowhere else).
  final AiProviderId provider;

  /// Allowed hosts and the loopback override.
  final HostAllowList allowList;

  /// Deadlines of a send attempt.
  final TransportTimeouts timeouts;

  /// Deadlines of a probe.
  final TransportTimeouts probeTimeouts;

  /// Retries of sends (probes never retry).
  final RetryPolicy retryPolicy;

  /// Shared per-provider pacing, if any.
  final RateLimiter? rateLimiter;

  /// `User-Agent`, the only identifying header (D-47).
  final String userAgent;

  /// The largest response body read; a larger one fails as malformed.
  final int maxResponseBytes;

  final TransportClock _clock;
  final Random _random;
  final TransportLogSink? _log;
  HttpClient? _client;
  bool _closed = false;

  /// Sends [prepared] with [key] if [ticket] covers its hash, retrying identical bytes per
  /// [retryPolicy]. [isTerminal] lets an adapter stop retries for a retryable status that is not
  /// transient (e.g. a 429 that means "quota used up"). Throws [AiFailure] for refusals and
  /// connection-level failures; returns the final HTTP response otherwise.
  Future<TransportResponse> send(
    PreparedRequest prepared,
    ApiKey key,
    AiSendTicket ticket, {
    CancelToken? cancel,
    bool Function(TransportResponse response)? isTerminal,
  }) async {
    final uri = _target(prepared.host, prepared.path);
    final hash = PreparedRequest.sha256Hex(prepared.bytes);
    if (prepared.provider != provider || ticket.provider != provider || hash != prepared.sha256 || !ticket.covers(provider, hash)) {
      _emit(TransportEventKind.refused, 0, failure: AiFailureKind.notConsented);
      throw const AiNotConsented();
    }
    return _run(
      uri: uri,
      method: prepared.method,
      headers: prepared.headers,
      body: prepared.bytes,
      key: key,
      deadlines: timeouts,
      policy: retryPolicy,
      cancel: cancel,
      isTerminal: isTerminal,
    );
  }

  /// A content-free `GET` [path] (key test, model list) under [consent]. No retries; 15 s total.
  /// [headers] may add provider headers (e.g. `anthropic-version`) but never a key.
  Future<TransportResponse> probe(
    String path,
    ApiKey key,
    ProviderProbeConsent consent, {
    Map<String, String> headers = const {},
    CancelToken? cancel,
  }) async {
    final lower = {for (final e in headers.entries) e.key.toLowerCase(): e.value};
    if (lower.keys.any((k) => ApiKeyHeader.names.contains(k) || k == 'cookie' || k == 'host' || k == 'user-agent')) {
      throw ArgumentError('Probe headers may not set a key, cookie, host or user agent.', 'headers');
    }
    if (Uri.parse(path).queryParameters.keys.any((k) => k.toLowerCase() == 'key')) {
      throw ArgumentError('A key never goes in the URL (D-47).', 'path');
    }
    final uri = _target(provider.host, path);
    if (consent.provider != provider) {
      _emit(TransportEventKind.refused, 0, failure: AiFailureKind.notConsented);
      throw const AiNotConsented();
    }
    return _run(
      uri: uri,
      method: 'GET',
      headers: lower,
      body: null,
      key: key,
      deadlines: probeTimeouts,
      policy: RetryPolicy.none,
      cancel: cancel,
    );
  }

  /// Closes the job's client; in-flight requests are aborted when [force].
  void close({bool force = true}) {
    _closed = true;
    _client?.close(force: force);
    _client = null;
  }

  Uri _target(String host, String path) {
    if (host.toLowerCase() != provider.host) {
      _emit(TransportEventKind.refused, 0, failure: AiFailureKind.hostNotAllowed);
      throw const AiHostNotAllowed();
    }
    try {
      final uri = allowList.resolve(host, path);
      if (!allowList.permits(uri)) throw const AiHostNotAllowed();
      return uri;
    } on AiHostNotAllowed {
      _emit(TransportEventKind.refused, 0, failure: AiFailureKind.hostNotAllowed);
      rethrow;
    }
  }

  HttpClient _httpClient() {
    if (_closed) throw StateError('This transport is closed.');
    return _client ??= HttpClient()
      ..connectionTimeout = timeouts.connect
      ..autoUncompress = true
      ..userAgent = userAgent
      ..idleTimeout = const Duration(seconds: 15);
  }

  Future<TransportResponse> _run({
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List? body,
    required ApiKey key,
    required TransportTimeouts deadlines,
    required RetryPolicy policy,
    CancelToken? cancel,
    bool Function(TransportResponse response)? isTerminal,
  }) async {
    var attempt = 0;
    while (true) {
      attempt++;
      if (cancel != null && cancel.isCancelled) throw _failed(const AiCancelled(), attempt);
      final lease = await rateLimiter?.acquire(cancel: cancel);
      TransportResponse? response;
      AiFailure? failure;
      try {
        _emit(TransportEventKind.attempt, attempt);
        response = await _attempt(uri, method, headers, body, key, deadlines, cancel, attempt);
      } on AiFailure catch (f) {
        failure = f;
      } finally {
        lease?.release();
      }

      Duration wait;
      if (failure != null) {
        if (!failure.retryable || attempt > policy.maxRetries) throw _failed(failure, attempt);
        wait = policy.backoffFor(attempt, _random);
      } else {
        final r = response!;
        _emit(TransportEventKind.response, attempt, status: r.statusCode);
        if (r.isSuccess) return r;
        if (r.statusCode == 429) rateLimiter?.noteRateLimited();
        if (!policy.isRetryableStatus(r.statusCode) || (isTerminal?.call(r) ?? false)) return r;
        final retryAfter = RetryPolicy.parseRetryAfter(r.headers['retry-after'], _clock.now());
        if (retryAfter != null && retryAfter > policy.maxRetryAfter) {
          throw _failed(AiRateLimited(retryAfter: retryAfter), attempt);
        }
        if (attempt > policy.maxRetries) return r;
        wait = retryAfter ?? policy.backoffFor(attempt, _random);
      }
      _emit(TransportEventKind.retry, attempt, wait: wait);
      await _wait(wait, cancel, attempt);
    }
  }

  AiFailure _failed(AiFailure f, int attempt) {
    _emit(TransportEventKind.failure, attempt, failure: f.kind);
    return f;
  }

  Future<void> _wait(Duration wait, CancelToken? cancel, int attempt) async {
    if (wait <= Duration.zero) return;
    if (cancel == null) return _clock.sleep(wait);
    final cancelled = Object();
    final winner = await Future.any<Object?>([_clock.sleep(wait).then((_) => null), cancel.whenCancelled.then((_) => cancelled)]);
    if (identical(winner, cancelled)) throw _failed(const AiCancelled(), attempt);
  }

  /// One HTTP attempt. Completes with the response or an [AiFailure]; errors that are not I/O
  /// (bugs, the test network guard) propagate unchanged.
  Future<TransportResponse> _attempt(
    Uri uri,
    String method,
    Map<String, String> headers,
    Uint8List? body,
    ApiKey key,
    TransportTimeouts deadlines,
    CancelToken? cancel,
    int attempt,
  ) {
    final result = Completer<TransportResponse>();
    HttpClientRequest? request;
    StreamSubscription<List<int>>? bodySub;
    var bodyHandedOver = false;
    TransportTimer? phase;
    TransportTimer? total;

    void finish() {
      phase?.cancel();
      total?.cancel();
    }

    void fail(Object error) {
      if (result.isCompleted) return;
      finish();
      result.completeError(error);
      request?.abort();
      unawaited(bodySub?.cancel());
    }

    AiFailure ioFailure(Object e) {
      if (request == null) return const AiOffline();
      return AiConnectionLost(maybeReceived: bodyHandedOver);
    }

    total = _clock.timer(deadlines.total, () => fail(const AiTimeout(TimeoutPhase.total)));
    phase = _clock.timer(deadlines.connect, () => fail(const AiTimeout(TimeoutPhase.connect)));
    if (cancel != null) unawaited(cancel.whenCancelled.then((_) => fail(const AiCancelled())));

    Future<void> run() async {
      final HttpClientRequest req;
      try {
        req = await _httpClient().openUrl(method, uri);
      } on IOException catch (e) {
        fail(ioFailure(e));
        return;
      }
      if (result.isCompleted) {
        req.abort();
        return;
      }
      request = req;
      phase?.cancel();
      req
        ..followRedirects = false
        ..maxRedirects = 0
        ..persistentConnection = true;
      req.headers.removeAll(HttpHeaders.cookieHeader);
      headers.forEach(req.headers.set);
      req.headers.set(provider.keyHeader.name, provider.keyHeader.valueFor(key.reveal()));
      if (body != null) {
        req.contentLength = body.length;
        req.add(body);
      } else {
        req.contentLength = 0;
      }
      phase = _clock.timer(deadlines.firstByte, () => fail(const AiTimeout(TimeoutPhase.firstByte)));
      bodyHandedOver = body != null;
      final HttpClientResponse response;
      try {
        response = await req.close();
      } on IOException catch (e) {
        fail(ioFailure(e));
        return;
      }
      if (result.isCompleted) {
        unawaited(response.drain<void>().catchError((Object _) {}));
        return;
      }
      phase?.cancel();
      final status = response.statusCode;
      if (status >= 300 && status < 400) {
        fail(AiProviderError(status)); // D-47: a redirect is an error, never followed
        unawaited(response.drain<void>().catchError((Object _) {}));
        return;
      }
      final out = <String, String>{};
      response.headers.forEach((name, values) => out[name.toLowerCase()] = values.join(', '));
      final bytes = BytesBuilder(copy: false);
      bodySub = response.listen(
        (chunk) {
          bytes.add(chunk);
          if (bytes.length > maxResponseBytes) fail(const AiMalformedResponse());
        },
        onError: (Object e) => fail(e is IOException ? AiConnectionLost(maybeReceived: true) : e),
        onDone: () {
          if (result.isCompleted) return;
          finish();
          result.complete(TransportResponse(statusCode: status, headers: out, body: bytes.takeBytes(), attempts: attempt));
        },
        cancelOnError: true,
      );
    }

    unawaited(run().catchError((Object e) {
      fail(e is IOException ? ioFailure(e) : e);
    }));
    return result.future;
  }

  void _emit(TransportEventKind kind, int attempt, {int? status, Duration? wait, AiFailureKind? failure}) {
    final sink = _log;
    if (sink == null) return;
    sink(TransportLogEvent(provider: provider, kind: kind, attempt: attempt, status: status, wait: wait, failure: failure));
  }

  @override
  String toString() => 'HttpTransport(${provider.name})';
}
