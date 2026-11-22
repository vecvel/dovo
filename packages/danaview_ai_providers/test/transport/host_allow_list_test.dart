// OWNER: AIS-08
//
// HostAllowList (D-66): exactly five hosts, https only, the loopback override honoured only with
// allowLoopback (the app passes !kReleaseMode) and only for loopback addresses.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

void main() {
  installNoNetwork();

  test('exactly the five D-66 hosts', () {
    expect(HostAllowList.providerHosts, {
      'generativelanguage.googleapis.com',
      'api.openai.com',
      'api.anthropic.com',
      'openrouter.ai',
      'api.x.ai',
    });
    expect(HostAllowList.fakeHostDefine, 'DANAVIEW_AI_FAKE_HOST');
  });

  test('provider hosts resolve to https; anything else is refused', () {
    final list = HostAllowList();
    expect(list.resolve('api.x.ai', '/v1/chat/completions'), Uri.parse('https://api.x.ai/v1/chat/completions'));
    for (final host in ['evil.example', 'api.openai.com.evil.example', 'openai.com', '127.0.0.1', 'localhost', '']) {
      expect(() => list.resolve(host, '/v1/models'), throwsA(isA<AiHostNotAllowed>()), reason: host);
    }
    expect(list.permits(Uri.parse('https://api.openai.com/v1/models')), isTrue);
    expect(list.permits(Uri.parse('http://api.openai.com/v1/models')), isFalse);
    expect(list.permits(Uri.parse('https://api.openai.com:8443/v1/models')), isFalse);
    expect(list.permits(Uri.parse('http://127.0.0.1:8080/api.openai.com/v1/models')), isFalse);
  });

  test('the loopback override is ignored without allowLoopback (release)', () {
    final list = HostAllowList(loopbackOverride: '127.0.0.1:9');
    expect(list.reroutesToLoopback, isFalse);
    expect(list.resolve('api.openai.com', '/v1/models'), Uri.parse('https://api.openai.com/v1/models'));
    expect(list.permits(Uri.parse('http://127.0.0.1:9/api.openai.com/v1/models')), isFalse);
  });

  test('with allowLoopback every provider reroutes to the loopback fake, host in the path', () {
    final list = HostAllowList(allowLoopback: true, loopbackOverride: '127.0.0.1:4567');
    expect(list.resolve('api.anthropic.com', '/v1/messages'), Uri.parse('http://127.0.0.1:4567/api.anthropic.com/v1/messages'));
    expect(() => list.resolve('evil.example', '/x'), throwsA(isA<AiHostNotAllowed>()));
    expect(list.permits(Uri.parse('http://127.0.0.1:4567/api.anthropic.com/v1/messages')), isTrue);
    expect(HostAllowList(allowLoopback: true, loopbackOverride: '[::1]:80').reroutesToLoopback, isTrue);
    expect(HostAllowList(allowLoopback: true).reroutesToLoopback, isFalse);
    expect(HostAllowList(allowLoopback: true, loopbackOverride: '').reroutesToLoopback, isFalse);
  });

  test('a non-loopback override is rejected outright', () {
    for (final bad in ['10.0.0.2:80', 'example.com:443', '127.0.0.1', 'http://127.0.0.1:80', '127.0.0.1:80/path', 'user@127.0.0.1:80']) {
      expect(() => HostAllowList(allowLoopback: true, loopbackOverride: bad), throwsArgumentError, reason: bad);
    }
  });

  test('fromEnvironment reads DANAVIEW_AI_FAKE_HOST (unset in tests)', () {
    final list = HostAllowList.fromEnvironment(allowLoopback: true);
    expect(list.loopbackOverride, isNull);
    expect(list.reroutesToLoopback, isFalse);
  });
}
