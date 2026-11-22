// OWNER: AIS-08
//
// Shared set-up for the transport tests: a loopback FakeLlmServer, a fake clock, a transport
// rerouted to the server, a log spy, and requests with their consent tickets.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';

/// A key that must never show up anywhere but its header.
const String secretKey = 'sk-test-SECRET-1234567890abcd';

/// Caption text that must never show up in logs or toString.
const String captionText = 'Meet me at the old lighthouse at midnight';

/// One transport test's world.
final class Harness {
  Harness._(this.server, this.clock, this.transport, this.log, this.limiter);

  /// Starts a server and a transport for [provider].
  static Future<Harness> start({
    AiProviderId provider = AiProviderId.openai,
    RetryPolicy retryPolicy = const RetryPolicy(),
    RateLimiter? limiter,
    FakeTransportClock? clock,
  }) async {
    final server = await FakeLlmServer.start();
    final c = clock ?? FakeTransportClock();
    final log = <TransportLogEvent>[];
    final transport = HttpTransport(
      provider: provider,
      allowList: HostAllowList(allowLoopback: true, loopbackOverride: server.authority),
      retryPolicy: retryPolicy,
      rateLimiter: limiter,
      clock: c,
      random: Random(7),
      log: log.add,
    );
    return Harness._(server, c, transport, log, limiter);
  }

  /// The fake provider server.
  final FakeLlmServer server;

  /// The fake clock.
  final FakeTransportClock clock;

  /// The transport under test.
  final HttpTransport transport;

  /// Every log event.
  final List<TransportLogEvent> log;

  /// The limiter, if any.
  final RateLimiter? limiter;

  /// A fresh key.
  ApiKey key() => ApiKey(secretKey);

  /// Stops everything.
  Future<void> close() async {
    transport.close();
    await server.close();
  }
}

/// A chat-completions-like body carrying [text].
PreparedRequest request({AiProviderId provider = AiProviderId.openai, String text = captionText, String? host}) => PreparedRequest(
      provider: provider,
      modelId: 'model-x',
      path: '/v1/chat/completions',
      headers: const {'content-type': 'application/json'},
      bytes: Uint8List.fromList(utf8.encode(jsonEncode({
        'model': 'model-x',
        'messages': [
          {'role': 'user', 'content': text},
        ],
      }))),
      host: host,
    );

/// The ticket of a consent to exactly [requests].
AiSendTicket ticketFor(List<PreparedRequest> requests, {AiProviderId? provider}) {
  final p = provider ?? requests.first.provider;
  final disclosure = AiSendDisclosure(
    provider: p,
    model: 'model-x',
    actionLabel: 'Clean up captions',
    items: requests.length,
    characters: 10,
    estInputTokens: TokenEstimate.of(10),
    maxOutputTokens: 100,
    payloadSha256: [for (final r in requests) r.sha256],
    totalBytes: requests.fold(0, (s, r) => s + r.bytes.length),
  );
  return AiSendConsent.accepted(disclosure, DateTime.utc(2026)).ticket;
}

/// A probe consent for [provider].
ProviderProbeConsent probeConsent(AiProviderId provider) =>
    ProviderProbeConsent.accepted(ProviderProbeDisclosure(provider: provider, kind: ProviderProbeKind.testKey), DateTime.utc(2026));
