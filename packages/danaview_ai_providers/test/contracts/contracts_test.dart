// OWNER: AIS-08
//
// Provider contracts (D-47, D-48, §3.5): provider ids and hosts, the redacted ApiKey, LlmRequest
// validation, PreparedRequest hashing and its header/URL rules, capabilities, usage and AiFailure.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

JsonSchemaSpec _schema() => JsonSchemaSpec(name: 'out', schema: {
      'type': 'object',
      'properties': {
        'items': {'type': 'array'},
      },
      'required': ['items'],
      'additionalProperties': false,
    });

void main() {
  installNoNetwork();

  group('AiProviderId', () {
    test('five providers, each with its D-66 host and D-47 key header', () {
      expect({for (final p in AiProviderId.values) p.name: (p.host, p.keyHeader)}, {
        'gemini': ('generativelanguage.googleapis.com', ApiKeyHeader.xGoogApiKey),
        'openai': ('api.openai.com', ApiKeyHeader.bearer),
        'anthropic': ('api.anthropic.com', ApiKeyHeader.xApiKey),
        'openrouter': ('openrouter.ai', ApiKeyHeader.bearer),
        'xai': ('api.x.ai', ApiKeyHeader.bearer),
      });
      expect(AiProviderId.tryParse('xai'), AiProviderId.xai);
      expect(AiProviderId.tryParse('genkit'), isNull);
      expect(ApiKeyHeader.bearer.valueFor('k'), 'Bearer k');
      expect(ApiKeyHeader.xApiKey.valueFor('k'), 'k');
      expect(ApiKeyHeader.names, {'authorization', 'x-api-key', 'x-goog-api-key'});
    });
  });

  group('ApiKey', () {
    test('toString is redacted; no JSON form; identity equality', () {
      final key = ApiKey('sk-live-abcdefgh1234');
      expect(key.toString(), 'ApiKey(redacted)');
      expect('$key', isNot(contains('abcdefgh')));
      expect(() => jsonEncode({'key': key}), throwsA(isA<JsonUnsupportedObjectError>()));
      expect(key == ApiKey('sk-live-abcdefgh1234'), isFalse);
      expect(key.reveal(), 'sk-live-abcdefgh1234');
      expect(key.last4, '1234');
    });

    test('wipe zeroes the bytes; reveal then throws', () {
      final source = Uint8List.fromList(utf8.encode('AIzaSecretValue'));
      final key = ApiKey.fromBytes(source);
      source.fillRange(0, source.length, 0); // the caller's copy is independent
      expect(key.reveal(), 'AIzaSecretValue');
      key.wipe();
      expect(key.isWiped, isTrue);
      expect(key.last4, '');
      expect(key.reveal, throwsStateError);
    });

    test('empty keys and keys that could split a header are refused without echoing them', () {
      for (final bad in ['', 'sk abc', 'sk-abc\r\nX-Evil: 1', 'tab\tkey', 'nul\u0000']) {
        expect(
          () => ApiKey(bad),
          throwsA(isA<ArgumentError>().having((e) => e.toString(), 'message', isNot(contains('X-Evil')))),
          reason: jsonEncode(bad),
        );
      }
    });
  });

  group('LlmRequest and parts', () {
    test('defaults and validation', () {
      final r = LlmRequest(contractId: 'dv.cleanup.v1', system: 'sys', parts: [const LlmPart.text('hi')], schema: _schema(), maxOutputTokens: 100);
      expect(r.temperature, 0.2);
      expect(r.hasAudio, isFalse);
      expect(() => r.parts.add(const LlmPart.text('x')), throwsUnsupportedError);
      expect(() => LlmRequest(contractId: 'c', system: 's', parts: const [], schema: _schema(), maxOutputTokens: 1), throwsArgumentError);
      expect(() => LlmRequest(contractId: 'c', system: 's', parts: [const LlmPart.text('a')], schema: _schema(), maxOutputTokens: 0),
          throwsArgumentError);
      expect(
          () => LlmRequest(contractId: 'c', system: 's', parts: [const LlmPart.text('a')], schema: _schema(), maxOutputTokens: 1, temperature: 3),
          throwsArgumentError);
    });

    test('audio parts copy their bytes and never print them', () {
      final wav = Uint8List.fromList([1, 2, 3]);
      final part = LlmPart.wavAudio(wav, label: 'c1') as LlmWavAudioPart;
      wav[0] = 9;
      expect(part.wavBytes, [1, 2, 3]);
      expect(() => part.wavBytes[0] = 5, throwsUnsupportedError);
      expect(part.toString(), 'LlmWavAudioPart(3 bytes)');
      expect(const LlmTextPart('secret caption').toString(), isNot(contains('secret')));
      final r = LlmRequest(contractId: 'c', system: 's', parts: [part], schema: _schema(), maxOutputTokens: 1);
      expect(r.hasAudio, isTrue);
    });
  });

  group('PreparedRequest', () {
    test('the hash is the SHA-256 of the bytes, computed here', () {
      final bytes = utf8.encode('{"a":1}');
      final p = PreparedRequest(
        provider: AiProviderId.openai,
        modelId: 'm',
        path: '/v1/chat/completions',
        headers: const {'Content-Type': 'application/json'},
        bytes: Uint8List.fromList(bytes),
      );
      expect(p.sha256, crypto.sha256.convert(bytes).toString());
      expect(p.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(p.host, 'api.openai.com');
      expect(p.method, 'POST');
      expect(p.headers, {'content-type': 'application/json'});
      expect(() => p.bytes[0] = 0, throwsUnsupportedError);
      expect(() => p.headers['x'] = 'y', throwsUnsupportedError);
    });

    test('json() encodes canonically: the same request gives the same hash', () {
      PreparedRequest make() =>
          PreparedRequest.json(provider: AiProviderId.gemini, modelId: 'g', path: '/v1beta/models/g:generateContent', json: {'b': 1, 'a': [1, 2]});
      expect(make().sha256, make().sha256);
      expect(utf8.decode(make().bytes), '{"b":1,"a":[1,2]}');
    });

    test('no key header, no key in the URL, no cookie/host/user-agent, absolute path only', () {
      PreparedRequest make({Map<String, String> headers = const {}, String path = '/v1/x', String method = 'POST'}) =>
          PreparedRequest(provider: AiProviderId.openai, modelId: 'm', path: path, headers: headers, bytes: Uint8List(0), method: method);
      for (final h in ['Authorization', 'x-api-key', 'X-Goog-Api-Key', 'cookie', 'Host', 'user-agent']) {
        expect(() => make(headers: {h: 'v'}), throwsArgumentError, reason: h);
      }
      expect(() => make(path: '/v1beta/models?key=abc'), throwsArgumentError);
      expect(() => make(path: '/v1beta/models?alt=json&KEY=abc'), throwsArgumentError);
      expect(() => make(path: 'v1/x'), throwsArgumentError);
      expect(() => make(path: 'https://api.openai.com/v1/x'), throwsArgumentError);
      expect(() => make(method: 'DELETE'), throwsArgumentError);
      expect(make(path: '/v1/models?pageSize=100').path, '/v1/models?pageSize=100');
    });

    test('toString shows sizes and a hash prefix, never the body', () {
      final p = PreparedRequest.json(provider: AiProviderId.openai, modelId: 'm', path: '/v1/x', json: {'text': 'private caption'});
      expect(p.toString(), isNot(contains('private')));
      expect(p.toString(), contains(p.sha256.substring(0, 12)));
    });
  });

  group('capabilities, models, usage, responses', () {
    test('conservative defaults: text only, no schema', () {
      const c = ProviderCapabilities.conservative;
      expect([c.text, c.audioInput, c.jsonSchema, c.jsonObject, c.streaming, c.imageInput, c.embeddings],
          [true, false, false, false, false, false, false]);
      expect(c.copyWith(audioInput: true).audioInput, isTrue);
      expect(c.copyWith(), c);
      expect(c.copyWith(jsonSchema: true), isNot(c));
      expect(const AiModelInfo(id: 'a', displayName: 'A', caps: c, curated: true),
          const AiModelInfo(id: 'a', displayName: 'A', caps: c, curated: true));
    });

    test('usage adds; responses never print the reply', () {
      const u = LlmUsage(inputTokens: 10, outputTokens: 5);
      expect((u + u).totalTokens, 30);
      const r = LlmResponse(json: '{"text":"very private"}', usage: u, finish: FinishReason.stop);
      expect(r.toString(), isNot(contains('private')));
    });
  });

  group('AiFailure', () {
    test('every kind has a type, a fixed toString and the D-48 retry rule', () {
      final all = <AiFailure>[
        const AiFailure.offline(),
        const AiFailure.timeout(TimeoutPhase.total),
        const AiFailure.connectionLost(maybeReceived: true),
        const AiFailure.keyMissing(),
        const AiFailure.keyInvalid(),
        const AiFailure.quotaExceeded(),
        const AiFailure.rateLimited(retryAfter: Duration(seconds: 3)),
        const AiFailure.modelUnavailable(),
        const AiFailure.requestTooLarge(),
        const AiFailure.contentBlocked(),
        const AiFailure.truncated(),
        const AiFailure.malformedResponse(),
        const AiFailure.providerError(502),
        const AiFailure.cancelled(),
        const AiFailure.hostNotAllowed(),
        const AiFailure.notConsented(),
      ];
      expect(all.map((f) => f.kind).toSet(), AiFailureKind.values.toSet());
      expect([for (final f in all) if (f.retryable) f.kind],
          [AiFailureKind.offline, AiFailureKind.timeout, AiFailureKind.connectionLost]);
      for (final f in all) {
        expect(f.toString(), startsWith('AiFailure.${f.kind.name}'));
      }
      String copy(AiFailure f) => switch (f) {
            AiOffline() => 'offline',
            AiTimeout(:final phase) => 'timeout ${phase.name}',
            AiConnectionLost(:final maybeReceived) => 'lost $maybeReceived',
            AiKeyMissing() => 'missing',
            AiKeyInvalid() => 'invalid',
            AiQuotaExceeded() => 'quota',
            AiRateLimited(:final retryAfter) => 'rate ${retryAfter?.inSeconds}',
            AiModelUnavailable() => 'model',
            AiRequestTooLarge() => 'large',
            AiContentBlocked() => 'blocked',
            AiTruncated() => 'truncated',
            AiMalformedResponse() => 'malformed',
            AiProviderError(:final status) => 'error $status',
            AiCancelled() => 'cancelled',
            AiHostNotAllowed() => 'host',
            AiNotConsented() => 'consent',
          };
      expect(copy(const AiFailure.rateLimited(retryAfter: Duration(seconds: 3))), 'rate 3');
    });

    test('statusFailure maps statuses when a body says nothing more', () {
      AiFailure map(int s, [Map<String, String> headers = const {}]) =>
          TransportResponse(statusCode: s, headers: headers, body: Uint8List(0), attempts: 1).statusFailure(DateTime.utc(2026));
      expect(map(401), isA<AiKeyInvalid>());
      expect(map(403), isA<AiKeyInvalid>());
      expect(map(402), isA<AiQuotaExceeded>());
      expect(map(404), isA<AiModelUnavailable>());
      expect(map(413), isA<AiRequestTooLarge>());
      expect(map(429, {'retry-after': '9'}), isA<AiRateLimited>().having((f) => f.retryAfter, 'retryAfter', const Duration(seconds: 9)));
      expect(map(500), isA<AiProviderError>().having((f) => f.status, 'status', 500));
    });
  });
}
