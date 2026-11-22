// OWNER: AIS-09
//
// GeminiProvider (AIS-09 acceptance): golden requests per contract shape (text-only, text + audio,
// schema mode) with the key redacted and never in the URL; hand-written responses for success,
// invalid JSON, schema-invalid, 400, 401, 403, 404, 413, 429 rate, 429 quota, 500, safety (prompt
// block and candidate stop) and length truncation, each mapped; the paged model list and key test
// from fixtures; the responseSchema conversion; quota 429s are not retried; no network.

import 'dart:convert';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../../support/no_network.dart';
import '../../transport/transport_harness.dart';
import '../openai/provider_fixtures.dart';

const _p = 'gemini';

void main() {
  installNoNetwork();

  late Harness h;
  late GeminiProvider provider;

  Future<void> start({RetryPolicy retryPolicy = RetryPolicy.none, List<AiModelInfo> live = const []}) async {
    h = await Harness.start(provider: AiProviderId.gemini, retryPolicy: retryPolicy);
    provider = GeminiProvider(transport: h.transport, clock: h.clock, liveModels: live);
  }

  tearDown(() => h.close());

  Future<LlmResponse> sendWith(PreparedRequest prepared, FakeReply reply) {
    h.server.enqueue(reply);
    return provider.send(h.key(), prepared, ticketFor([prepared]));
  }

  group('golden requests', () {
    Future<void> golden(String name, String model, LlmRequest request) async {
      final prepared = provider.prepare(model, request);
      await sendWith(prepared, replyFromFixture(_p, 'success'));
      final hit = h.server.hits.single;
      expect(hit.providerHost, 'generativelanguage.googleapis.com');
      expect(hit.sha256, prepared.sha256);
      expect(hit.headers.containsKey('authorization'), isFalse);
      expect(hit.uri.query, isEmpty, reason: 'no URL key form (D-47)');
      expectGoldenRequest(_p, name, hit, ApiKeyHeader.xGoogApiKey);
    }

    test('text-only on a model without JSON mode: schema in the system instruction', () async {
      await start(live: const [
        AiModelInfo(id: 'gemma-3-27b-it', displayName: 'Gemma 3 27B', caps: ProviderCapabilities.conservative),
      ]);
      await golden('text_only', 'gemma-3-27b-it', cleanupRequest());
    });

    test('text + audio: inline_data audio/wav parts with labels, schema mode', () async {
      await start();
      await golden('text_audio', 'gemini-2.5-flash', emotionRequest());
    });

    test('schema mode: responseMimeType and the converted responseSchema', () async {
      await start();
      await golden('schema', 'gemini-2.5-flash-lite', cleanupRequest());
    });
  });

  group('prepare', () {
    test('accepts a models/ prefix and refuses ids that would change the path', () async {
      await start();
      expect(provider.prepare('models/gemini-2.5-flash', cleanupRequest()).path, '/v1beta/models/gemini-2.5-flash:generateContent');
      for (final bad in ['a/b', 'gemini-2.5-flash:streamGenerateContent', 'x?alt=sse', 'x#y', 'has space', '']) {
        expect(() => provider.prepare(bad, cleanupRequest()), throwsArgumentError, reason: bad);
      }
    });

    test('refuses audio on a text-only model and a body above the model limit', () async {
      await start(live: const [
        AiModelInfo(id: 'tiny', displayName: 'Tiny', caps: ProviderCapabilities(audioInput: true, maxRequestBytes: 512)),
      ]);
      expect(() => provider.prepare('gemma-3-27b-it', emotionRequest()), throwsArgumentError);
      expect(() => provider.prepare('tiny', emotionRequest()), throwsArgumentError);
    });

    test('JSON mode without schema sets only responseMimeType', () async {
      await start(live: const [
        AiModelInfo(id: 'json-only', displayName: 'JSON only', caps: ProviderCapabilities(jsonObject: true)),
      ]);
      final body = jsonDecode(utf8.decode(provider.prepare('json-only', cleanupRequest()).bytes)) as Map<String, Object?>;
      expect(body['generationConfig'], {'temperature': 0.2, 'maxOutputTokens': 1200, 'responseMimeType': 'application/json'});
    });
  });

  group('responseSchema conversion', () {
    test('upper-case types, nullable, enum format, propertyOrdering, no additionalProperties', () {
      final s = geminiSchemaOf(emotionSchema());
      expect(s, {
        'type': 'OBJECT',
        'properties': {
          'items': {
            'type': 'ARRAY',
            'items': {
              'type': 'OBJECT',
              'properties': {
                'id': {'type': 'STRING'},
                'label': {
                  'type': 'STRING',
                  'format': 'enum',
                  'enum': ['neutral', 'happy', 'sad', 'angry'],
                },
                'confidence': {'type': 'NUMBER', 'minimum': 0, 'maximum': 1},
                'note': {'type': 'STRING', 'nullable': true, 'description': 'Optional reason, at most one sentence.'},
              },
              'propertyOrdering': ['id', 'label', 'confidence', 'note'],
              'required': ['id', 'label', 'confidence'],
            },
            'minItems': 1,
          },
        },
        'propertyOrdering': ['items'],
        'required': ['items'],
      });
    });

    test('several non-null types become anyOf; a non-string enum is dropped', () {
      final s = geminiSchemaOf(JsonSchemaSpec(name: 'x', schema: {
        'type': 'object',
        'properties': {
          'v': {
            'type': ['string', 'integer', 'null'],
          },
          'n': {
            'type': 'integer',
            'enum': [1, 2, 3],
          },
        },
      }));
      final props = s['properties']! as Map<String, Object?>;
      expect(props['v'], {
        'anyOf': [
          {'type': 'STRING'},
          {'type': 'INTEGER'},
        ],
        'nullable': true,
      });
      expect(props['n'], {'type': 'INTEGER'});
    });
  });

  group('responses', () {
    test('success: the candidate text, usage and stop', () async {
      await start();
      final req = emotionRequest();
      final res = await sendWith(provider.prepare('gemini-2.5-flash', req), replyFromFixture(_p, 'success'));
      expect(res.finish, FinishReason.stop);
      expect(res.usage, const LlmUsage(inputTokens: 198, outputTokens: 41));
      expect(req.schema.validate(extractJsonObject(res.json)), isEmpty);
    });

    test('split text parts are joined; thought parts are skipped and their tokens count as output', () async {
      await start();
      final req = emotionRequest();
      final res = await sendWith(provider.prepare('gemini-2.5-flash', req), replyFromFixture(_p, 'success_split_thought'));
      expect(res.json, isNot(contains('Considering')));
      expect(req.schema.validate(extractJsonObject(res.json)), isEmpty);
      expect(res.usage, const LlmUsage(inputTokens: 198, outputTokens: 98));
    });

    test('invalid JSON comes back as text and fails local extraction (D-51)', () async {
      await start();
      final res = await sendWith(provider.prepare('gemini-2.5-flash', emotionRequest()), replyFromFixture(_p, 'invalid_json'));
      expect(() => extractJsonObject(res.json), throwsA(isA<JsonExtractException>()));
    });

    test('schema-invalid JSON comes back as text and fails the schema (D-51)', () async {
      await start();
      final req = emotionRequest();
      final res = await sendWith(provider.prepare('gemini-2.5-flash', req), replyFromFixture(_p, 'schema_invalid'));
      expect(req.schema.validate(extractJsonObject(res.json)), [const SchemaViolation('/items/0/label', SchemaViolationKind.notInEnum)]);
    });

    test('MAX_TOKENS: partial text with finish length, also when thinking used the whole cap', () async {
      await start();
      final prepared = provider.prepare('gemini-2.5-flash', emotionRequest());
      final res = await sendWith(prepared, replyFromFixture(_p, 'length'));
      expect(res.finish, FinishReason.length);
      expect(res.usage, const LlmUsage(inputTokens: 198, outputTokens: 800));
      final empty = await sendWith(prepared, replyFromFixture(_p, 'length_no_text'));
      expect(empty.finish, FinishReason.length);
      expect(empty.json, isEmpty);
      expect(empty.usage, const LlmUsage(inputTokens: 198, outputTokens: 800));
    });

    final failures = <String, Matcher>{
      'safety_prompt': isA<AiContentBlocked>(),
      'safety_candidate': isA<AiContentBlocked>(),
      'malformed_envelope': isA<AiMalformedResponse>(),
      'error_400': isA<AiProviderError>().having((e) => e.status, 'status', 400),
      'error_400_key': isA<AiKeyInvalid>(),
      'error_400_tokens': isA<AiRequestTooLarge>(),
      'error_400_location': isA<AiProviderError>().having((e) => e.status, 'status', 400),
      'error_401': isA<AiKeyInvalid>(),
      'error_403': isA<AiKeyInvalid>(),
      'error_404': isA<AiModelUnavailable>(),
      'error_413': isA<AiRequestTooLarge>(),
      'error_429_rate': isA<AiRateLimited>().having((e) => e.retryAfter, 'retryAfter', const Duration(seconds: 43)),
      'error_429_quota': isA<AiQuotaExceeded>(),
      'error_500': isA<AiProviderError>().having((e) => e.status, 'status', 500),
    };
    for (final MapEntry(key: name, value: matcher) in failures.entries) {
      test('$name maps to its failure', () async {
        await start();
        final prepared = provider.prepare('gemini-2.5-flash', emotionRequest());
        await expectLater(sendWith(prepared, replyFromFixture(_p, name)), throwsA(matcher));
        expect(h.server.hits, hasLength(1));
      });
    }

    test('a per-day quota 429 is not retried; a per-minute one is (identical bytes)', () async {
      await start(retryPolicy: const RetryPolicy());
      final prepared = provider.prepare('gemini-2.5-flash', emotionRequest());
      await expectLater(sendWith(prepared, replyFromFixture(_p, 'error_429_quota')), throwsA(isA<AiQuotaExceeded>()));
      expect(h.server.hits, hasLength(1));

      h.server.enqueueAll([replyFromFixture(_p, 'error_429_rate'), replyFromFixture(_p, 'error_429_rate')]);
      await expectLater(sendWith(prepared, replyFromFixture(_p, 'error_429_rate')), throwsA(isA<AiRateLimited>()));
      expect(h.server.hits, hasLength(4));
      expect(h.server.hits.map((x) => x.sha256).toSet(), {prepared.sha256});
    });

    test('parseDuration reads protobuf durations', () {
      expect(GeminiProvider.parseDuration('43s'), const Duration(seconds: 43));
      expect(GeminiProvider.parseDuration('1.5s'), const Duration(milliseconds: 1500));
      expect(GeminiProvider.parseDuration('soon'), isNull);
    });
  });

  group('models', () {
    test('listModels follows pages and keeps generateContent text models', () async {
      await start();
      h.server.enqueueAll([
        FakeReply.json(200, readFixture(_p, 'models_page1.json')),
        FakeReply.json(200, readFixture(_p, 'models_page2.json')),
      ]);
      final models = await provider.listModels(h.key(), probeConsent(AiProviderId.gemini));
      expect(models.map((m) => m.id), ['gemini-2.0-flash', 'gemini-2.5-flash', 'gemini-2.5-pro', 'gemma-3-27b-it']);
      final byId = {for (final m in models) m.id: m};
      expect(byId['gemini-2.5-flash']!.caps, GeminiProvider.curated.first.caps);
      expect(byId['gemini-2.5-flash']!.curated, isFalse);
      expect(byId['gemini-2.0-flash']!.caps.audioInput, isTrue);
      expect(byId['gemini-2.0-flash']!.caps.jsonSchema, isTrue);
      expect(byId['gemini-2.0-flash']!.caps.maxOutputTokens, 8192);
      expect(byId['gemini-2.0-flash']!.displayName, 'Gemini 2.0 Flash');
      expect(byId['gemma-3-27b-it']!.caps.jsonSchema, isFalse);
      expect(byId['gemma-3-27b-it']!.caps.audioInput, isFalse);
      expect(byId['gemma-3-27b-it']!.caps.contextTokens, 131072);

      final hits = h.server.hits;
      expect(hits.map((x) => x.method), ['GET', 'GET']);
      expect(hits[0].path, '/v1beta/models?pageSize=1000');
      expect(hits[1].path, '/v1beta/models?pageSize=1000&pageToken=Chxtb2RlbHMvZ2VtaW5pLTIuNS1mbGFzaC1pbWFnZQ%3D%3D');
      for (final hit in hits) {
        expect(hit.uri.queryParameters.keys.map((k) => k.toLowerCase()), isNot(contains('key')));
        expect(goldenOf(hit, ApiKeyHeader.xGoogApiKey)['headers'], {'user-agent': 'Danaview/1.0.0', 'x-goog-api-key': '<redacted>'});
      }
      expect(provider.capabilitiesOf('gemini-2.0-flash').audioInput, isTrue);
      expect(provider.capabilitiesOf('models/gemini-2.5-pro'), GeminiProvider.curated.last.caps);
      expect(provider.capabilitiesOf('gemini-unknown'), ProviderCapabilities.conservative);
    });

    test('testKey: valid with the models; an invalid key (400 API_KEY_INVALID) is rejected', () async {
      await start();
      h.server.enqueue(FakeReply.json(200, readFixture(_p, 'models_page2.json')));
      expect(await provider.testKey(h.key(), probeConsent(AiProviderId.gemini)),
          isA<KeyValid>().having((k) => k.models.map((m) => m.id), 'models', ['gemini-2.5-pro']));
      h.server.enqueue(replyFromFixture(_p, 'error_400_key'));
      expect(await provider.testKey(h.key(), probeConsent(AiProviderId.gemini)),
          isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiKeyInvalid>()));
      h.server.enqueue(replyFromFixture(_p, 'malformed_envelope'));
      expect(await provider.testKey(h.key(), probeConsent(AiProviderId.gemini)),
          isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiMalformedResponse>()));
    });

    test('curated models take audio and schema mode', () {
      expect(GeminiProvider.curated.map((m) => m.id), ['gemini-2.5-flash', 'gemini-2.5-flash-lite', 'gemini-2.5-pro']);
      expect(GeminiProvider.curated.every((m) => m.curated && m.caps.audioInput && m.caps.jsonSchema), isTrue);
    });
  });
}
