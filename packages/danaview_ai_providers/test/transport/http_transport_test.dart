// OWNER: AIS-08
//
// HttpTransport against the loopback FakeLlmServer with a fake clock (AIS-08 acceptance): success;
// retries for each retryable status; no retry for 400/401/403/404/413; Retry-After honoured and
// capped; timeouts; cancel mid-flight; a redirect is an error; a non-allow-listed host and a body
// hash outside the ticket are refused before connecting; the key never appears in the URL, the
// logs or any toString.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';
import 'transport_harness.dart';

void main() {
  installNoNetwork();

  late Harness h;
  tearDown(() => h.close());

  Matcher between(Duration lo, Duration hi) =>
      predicate<Duration>((d) => d >= lo && d <= hi, 'between ${lo.inMilliseconds} and ${hi.inMilliseconds} ms');

  group('success', () {
    test('sends the exact bytes once, with the key in its header only', () async {
      h = await Harness.start();
      h.server.enqueue(FakeReply.json(200, {'ok': true}));
      final req = request();
      final res = await h.transport.send(req, h.key(), ticketFor([req]));
      expect(res.statusCode, 200);
      expect(jsonDecode(utf8.decode(res.body)), {'ok': true});
      expect(res.attempts, 1);
      final hit = h.server.hits.single;
      expect(hit.method, 'POST');
      expect(hit.providerHost, 'api.openai.com');
      expect(hit.path, '/v1/chat/completions');
      expect(hit.sha256, req.sha256);
      expect(hit.headers['authorization'], 'Bearer $secretKey');
      expect(hit.headers['user-agent'], 'Danaview/1.0.0');
      expect(hit.headers['content-type'], startsWith('application/json'));
      expect(hit.headers.containsKey('cookie'), isFalse);
      expect(hit.headers.containsKey('x-api-key'), isFalse);
      expect(hit.headers.containsKey('x-goog-api-key'), isFalse);
      expect(h.clock.sleeps, isEmpty);
    });

    test('each provider gets its key in its own header', () async {
      for (final (provider, header, value) in [
        (AiProviderId.gemini, 'x-goog-api-key', secretKey),
        (AiProviderId.anthropic, 'x-api-key', secretKey),
        (AiProviderId.openrouter, 'authorization', 'Bearer $secretKey'),
        (AiProviderId.xai, 'authorization', 'Bearer $secretKey'),
      ]) {
        h = await Harness.start(provider: provider);
        h.server.enqueue(FakeReply.json(200, {}));
        final req = request(provider: provider);
        await h.transport.send(req, h.key(), ticketFor([req]));
        final hit = h.server.hits.single;
        expect(hit.providerHost, provider.host);
        expect(hit.headers[header], value, reason: provider.name);
        final others = ApiKeyHeader.names.difference({header});
        expect(hit.headers.keys.toSet().intersection(others), isEmpty, reason: provider.name);
        await h.close();
      }
      h = await Harness.start();
    });

    test('a gzip response is decompressed', () async {
      h = await Harness.start();
      h.server.enqueue(FakeReply.json(200, {'text': 'zipped'}, gzip: true));
      final req = request();
      final res = await h.transport.send(req, h.key(), ticketFor([req]));
      expect(jsonDecode(utf8.decode(res.body)), {'text': 'zipped'});
      expect(h.server.hits.single.headers['accept-encoding'], contains('gzip'));
    });

    test('a probe is a GET without a body, never retried', () async {
      h = await Harness.start(provider: AiProviderId.anthropic);
      h.server.enqueue(FakeReply.json(503, {}));
      final res = await h.transport.probe('/v1/models', h.key(), probeConsent(AiProviderId.anthropic),
          headers: {'anthropic-version': '2023-06-01'});
      expect(res.statusCode, 503);
      final hit = h.server.hits.single;
      expect(hit.method, 'GET');
      expect(hit.body, isEmpty);
      expect(hit.headers['x-api-key'], secretKey);
      expect(hit.headers['anthropic-version'], '2023-06-01');
    });
  });

  group('retries (identical bytes)', () {
    for (final status in [408, 429, 500, 502, 503, 504]) {
      test('$status is retried with backoff, then succeeds', () async {
        h = await Harness.start();
        h.server.enqueueAll([FakeReply.json(status, {}), FakeReply.json(200, {'ok': 1})]);
        final req = request();
        final res = await h.transport.send(req, h.key(), ticketFor([req]));
        expect(res.statusCode, 200);
        expect(res.attempts, 2);
        expect(h.server.hits.map((e) => e.sha256), [req.sha256, req.sha256]);
        expect(h.clock.sleeps.single, between(const Duration(milliseconds: 1500), const Duration(milliseconds: 2500)));
      });
    }

    test('at most 2 retries (2 s then 4 s, ±25 %); the last response is returned', () async {
      h = await Harness.start();
      h.server.enqueueAll([for (var i = 0; i < 4; i++) FakeReply.json(503, {})]);
      final req = request();
      final res = await h.transport.send(req, h.key(), ticketFor([req]));
      expect(res.statusCode, 503);
      expect(res.attempts, 3);
      expect(h.server.hits, hasLength(3));
      expect(h.server.queued, 1);
      expect(h.clock.sleeps, [
        between(const Duration(milliseconds: 1500), const Duration(milliseconds: 2500)),
        between(const Duration(milliseconds: 3000), const Duration(milliseconds: 5000)),
      ]);
    });

    for (final status in [400, 401, 403, 404, 413]) {
      test('$status is not retried', () async {
        h = await Harness.start();
        h.server.enqueueAll([FakeReply.json(status, {'error': 'x'}), FakeReply.json(200, {})]);
        final req = request();
        final res = await h.transport.send(req, h.key(), ticketFor([req]));
        expect(res.statusCode, status);
        expect(res.attempts, 1);
        expect(h.server.hits, hasLength(1));
        expect(h.clock.sleeps, isEmpty);
      });
    }

    test('an adapter can stop retries for a terminal 429 (quota)', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.json(429, {'error': {'code': 'insufficient_quota'}}), FakeReply.json(200, {})]);
      final req = request();
      final res = await h.transport.send(req, h.key(), ticketFor([req]),
          isTerminal: (r) => utf8.decode(r.body).contains('insufficient_quota'));
      expect(res.statusCode, 429);
      expect(h.server.hits, hasLength(1));
      expect(res.statusFailure(h.clock.now()), isA<AiRateLimited>());
    });

    test('a dropped connection is retried; with no retries it is connectionLost(maybeReceived)', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.special(FakeReplyMode.drop), FakeReply.json(200, {})]);
      final req = request();
      final res = await h.transport.send(req, h.key(), ticketFor([req]));
      expect(res.attempts, 2);
      await h.close();

      h = await Harness.start(retryPolicy: RetryPolicy.none);
      h.server.enqueue(FakeReply.special(FakeReplyMode.drop));
      await expectLater(
        h.transport.send(req, h.key(), ticketFor([req])),
        throwsA(isA<AiConnectionLost>().having((f) => f.maybeReceived, 'maybeReceived', isTrue)),
      );
    });

    test('nobody listening is offline: nothing was sent', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close();
      h = await Harness.start(retryPolicy: RetryPolicy.none);
      final transport = HttpTransport(
        provider: AiProviderId.openai,
        allowList: HostAllowList(allowLoopback: true, loopbackOverride: '127.0.0.1:$deadPort'),
        retryPolicy: RetryPolicy.none,
        clock: h.clock,
      );
      final req = request();
      await expectLater(transport.send(req, h.key(), ticketFor([req])), throwsA(isA<AiOffline>()));
      transport.close();
    });
  });

  group('Retry-After', () {
    test('delta-seconds are honoured instead of the backoff', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.json(429, {}, headers: {'retry-after': '7'}), FakeReply.json(200, {})]);
      final req = request();
      await h.transport.send(req, h.key(), ticketFor([req]));
      expect(h.clock.sleeps, [const Duration(seconds: 7)]);
    });

    test('an HTTP date is honoured relative to the clock', () async {
      h = await Harness.start();
      final at = HttpDate.format(h.clock.now().add(const Duration(seconds: 30)));
      h.server.enqueueAll([FakeReply.json(503, {}, headers: {'retry-after': at}), FakeReply.json(200, {})]);
      final req = request();
      await h.transport.send(req, h.key(), ticketFor([req]));
      expect(h.clock.sleeps, [const Duration(seconds: 30)]);
    });

    test('60 s is waited out; longer fails as rateLimited at once', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.json(429, {}, headers: {'retry-after': '60'}), FakeReply.json(200, {})]);
      final req = request();
      await h.transport.send(req, h.key(), ticketFor([req]));
      expect(h.clock.sleeps, [const Duration(seconds: 60)]);

      h.server.enqueueAll([FakeReply.json(429, {}, headers: {'retry-after': '120'}), FakeReply.json(200, {})]);
      await expectLater(
        h.transport.send(req, h.key(), ticketFor([req])),
        throwsA(isA<AiRateLimited>().having((f) => f.retryAfter, 'retryAfter', const Duration(seconds: 120))),
      );
      expect(h.server.hits, hasLength(3));
      expect(h.clock.sleeps, hasLength(1));
    });

    test('a 429 drops the limiter to one request in flight', () async {
      final limiter = RateLimiter(clock: FakeTransportClock());
      h = await Harness.start(limiter: limiter);
      h.server.enqueueAll([FakeReply.json(429, {}), FakeReply.json(200, {})]);
      final req = request();
      await h.transport.send(req, h.key(), ticketFor([req]));
      expect(limiter.concurrency, 1);
      expect(limiter.inFlight, 0);
    });
  });

  group('timeouts (fake clock)', () {
    test('no response headers within 90 s is a first-byte timeout', () async {
      h = await Harness.start(retryPolicy: RetryPolicy.none);
      h.server.enqueue(FakeReply.special(FakeReplyMode.hang));
      final req = request();
      final sending = h.transport.send(req, h.key(), ticketFor([req]));
      await h.server.hitStream.first;
      h.clock.advance(const Duration(seconds: 89));
      h.clock.advance(const Duration(seconds: 1));
      await expectLater(sending, throwsA(isA<AiTimeout>().having((t) => t.phase, 'phase', TimeoutPhase.firstByte)));
    });

    test('a body that stalls past 180 s is a total timeout', () async {
      h = await Harness.start(retryPolicy: RetryPolicy.none);
      h.server.enqueue(FakeReply.special(FakeReplyMode.stallBody));
      final req = request();
      final sending = h.transport.send(req, h.key(), ticketFor([req]));
      await h.server.hitStream.first;
      // Let the response headers arrive (real loopback I/O) before moving the clock.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      h.clock.advance(const Duration(seconds: 179));
      var done = false;
      unawaited(sending.then((_) {}, onError: (Object _) {}).whenComplete(() => done = true));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(done, isFalse, reason: 'headers arrived, so neither first-byte nor total has fired');
      h.clock.advance(const Duration(seconds: 1));
      await expectLater(sending, throwsA(isA<AiTimeout>().having((t) => t.phase, 'phase', TimeoutPhase.total)));
    });

    test('a timeout is retried with identical bytes', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.special(FakeReplyMode.hang), FakeReply.json(200, {})]);
      final req = request();
      final sending = h.transport.send(req, h.key(), ticketFor([req]));
      await h.server.hitStream.first;
      h.clock.advance(const Duration(seconds: 90));
      final res = await sending;
      expect(res.attempts, 2);
      expect(h.server.hits.map((e) => e.sha256).toSet(), {req.sha256});
    });
  });

  group('cancel', () {
    test('mid-flight: the request is aborted and fails as cancelled', () async {
      h = await Harness.start();
      final gate = Completer<void>();
      h.server.enqueue(FakeReply.json(200, {}, gate: gate.future));
      final req = request();
      final cancel = CancelToken();
      final sending = h.transport.send(req, h.key(), ticketFor([req]), cancel: cancel);
      await h.server.hitStream.first;
      cancel.cancel();
      await expectLater(sending, throwsA(isA<AiCancelled>()));
      gate.complete();
      expect(h.server.hits, hasLength(1));
      expect(h.log.last.failure, AiFailureKind.cancelled);
    });

    test('before sending: nothing connects', () async {
      h = await Harness.start();
      final req = request();
      final cancel = CancelToken()..cancel();
      await expectLater(h.transport.send(req, h.key(), ticketFor([req]), cancel: cancel), throwsA(isA<AiCancelled>()));
      expect(h.server.hits, isEmpty);
    });

    test('during a backoff wait', () async {
      final clock = FakeTransportClock(instantSleeps: false);
      h = await Harness.start(clock: clock);
      h.server.enqueue(FakeReply.json(503, {}));
      final req = request();
      final cancel = CancelToken();
      final sending = h.transport.send(req, h.key(), ticketFor([req]), cancel: cancel);
      while (clock.sleeps.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      cancel.cancel();
      await expectLater(sending, throwsA(isA<AiCancelled>()));
      expect(h.server.hits, hasLength(1));
    });
  });

  group('refusals before connecting', () {
    test('a redirect is an error and is not followed', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.redirect('http://127.0.0.1:1/elsewhere'), FakeReply.json(200, {})]);
      final req = request();
      await expectLater(
        h.transport.send(req, h.key(), ticketFor([req])),
        throwsA(isA<AiProviderError>().having((f) => f.status, 'status', 302)),
      );
      expect(h.server.hits, hasLength(1));
    });

    test('a non-allow-listed host is refused before connecting', () async {
      h = await Harness.start();
      final req = request(host: 'evil.example');
      await expectLater(h.transport.send(req, h.key(), ticketFor([req])), throwsA(isA<AiHostNotAllowed>()));
      expect(h.server.hits, isEmpty);
      expect(h.log.single.kind, TransportEventKind.refused);
    });

    test("another provider's host is refused (a key goes only to its own provider)", () async {
      h = await Harness.start(provider: AiProviderId.openai);
      final req = request(provider: AiProviderId.anthropic);
      await expectLater(h.transport.send(req, h.key(), ticketFor([req])), throwsA(isA<AiHostNotAllowed>()));
      final probe = h.transport.probe('/v1/models', h.key(), probeConsent(AiProviderId.anthropic));
      await expectLater(probe, throwsA(isA<AiNotConsented>()));
      expect(h.server.hits, isEmpty);
    });

    test('a body hash outside the ticket is refused before connecting', () async {
      h = await Harness.start();
      final consented = request(text: 'what the user saw');
      final changed = request(text: 'what the user saw!');
      await expectLater(h.transport.send(changed, h.key(), ticketFor([consented])), throwsA(isA<AiNotConsented>()));
      expect(h.server.hits, isEmpty);
      h.server.enqueue(FakeReply.json(200, {}));
      await h.transport.send(consented, h.key(), ticketFor([consented]));
      expect(h.server.hits.single.sha256, consented.sha256);
    });
  });

  group('the key stays secret', () {
    test('never in the URL, the logs (spy) or any toString', () async {
      h = await Harness.start();
      h.server.enqueueAll([FakeReply.json(500, {}), FakeReply.json(200, {'answer': captionText})]);
      final req = request();
      final key = h.key();
      final ticket = ticketFor([req]);
      final res = await h.transport.send(req, key, ticket);
      final hit = h.server.hits.last;
      expect(hit.uri.toString(), isNot(contains(secretKey)));
      expect(hit.uri.query, isEmpty);
      expect(utf8.decode(hit.body), isNot(contains(secretKey)));
      final headerHits = hit.headers.entries.where((e) => e.value.contains(secretKey)).map((e) => e.key);
      expect(headerHits, ['authorization']);
      expect(h.log, isNotEmpty);
      final texts = [
        ...h.log.map((e) => e.toString()),
        key.toString(),
        req.toString(),
        ticket.toString(),
        res.toString(),
        h.transport.toString(),
        const AiRateLimited(retryAfter: Duration(seconds: 3)).toString(),
      ];
      for (final t in texts) {
        expect(t, isNot(contains(secretKey)));
        expect(t, isNot(contains(secretKey.substring(secretKey.length - 8))));
        expect(t, isNot(contains(captionText)));
        expect(t, isNot(contains('/v1/chat')));
      }
    });
  });
}
