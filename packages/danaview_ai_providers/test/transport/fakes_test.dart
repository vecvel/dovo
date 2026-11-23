// OWNER: AIS-08
//
// The loopback FakeLlmServer and FakeTransportClock (§3.10): 127.0.0.1 only, hits recorded with
// provider host and body hash, scripted replies and latency; the clock fires timers only when moved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

void main() {
  installNoNetwork();

  test('the server binds 127.0.0.1, records hits and plays the queue, then the handler', () async {
    final server = await FakeLlmServer.start();
    expect(server.authority, '127.0.0.1:${server.port}');
    server
      ..enqueue(FakeReply.json(201, {'n': 1}, latency: const Duration(milliseconds: 20)))
      ..onRequest = (hit) => FakeReply.json(200, {'path': hit.path});
    final client = HttpClient();
    Future<(int, String)> post(String path, String body) async {
      final req = await client.postUrl(Uri.parse('http://${server.authority}$path'));
      req.write(body);
      final res = await req.close();
      return (res.statusCode, await utf8.decodeStream(res));
    }

    expect(await post('/api.openai.com/v1/chat/completions', 'abc'), (201, '{"n":1}'));
    expect(await post('/api.x.ai/v1/models?x=1', ''), (200, '{"path":"/v1/models?x=1"}'));
    final hit = server.hits.first;
    expect(hit.providerHost, 'api.openai.com');
    expect(hit.path, '/v1/chat/completions');
    expect(hit.sha256, PreparedRequest.sha256Hex(utf8.encode('abc')));
    expect(server.hits.last.providerHost, 'api.x.ai');
    server.onRequest = null;
    expect((await post('/api.x.ai/v1/x', '')).$1, 500);
    client.close(force: true);
    await server.close();
  });

  test('the fake clock fires timers in order only when advanced; sleeps are recorded', () async {
    final clock = FakeTransportClock();
    final fired = <String>[];
    clock.timer(const Duration(seconds: 10), () => fired.add('b'));
    clock.timer(const Duration(seconds: 5), () => fired.add('a'));
    final cancelled = clock.timer(const Duration(seconds: 7), () => fired.add('x'));
    cancelled.cancel();
    clock.advance(const Duration(seconds: 4));
    expect(fired, isEmpty);
    clock.advance(const Duration(seconds: 6));
    expect(fired, ['a', 'b']);
    expect(clock.now(), DateTime.utc(2026).add(const Duration(seconds: 10)));
    await clock.sleep(const Duration(seconds: 2));
    expect(clock.sleeps, [const Duration(seconds: 2)]);
    expect(clock.now(), DateTime.utc(2026).add(const Duration(seconds: 12)));

    final manual = FakeTransportClock(instantSleeps: false);
    var woke = false;
    unawaited(manual.sleep(const Duration(seconds: 3)).then((_) => woke = true));
    await Future<void>.delayed(Duration.zero);
    expect(woke, isFalse);
    await manual.elapse(const Duration(seconds: 3));
    expect(woke, isTrue);
  });
}
