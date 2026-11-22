// OWNER: AIS-09
//
// OpenAiProvider and the OpenAI-compatible base (AIS-09 acceptance): golden requests per contract
// shape (text-only, text + audio, schema mode, schema on a reasoning model) with the key redacted;
// hand-written responses for success, invalid JSON, schema-invalid, 400, 401, 403, 404, 413, 429
// rate, 429 quota, 500, safety (refusal and content filter) and length truncation, each mapped;
// key test and model list from fixtures; quota 429s are not retried; no network.

import 'dart:convert';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../../support/no_network.dart';
import '../../transport/transport_harness.dart';
import 'provider_fixtures.dart';

const _p = 'openai';

void main() {
  installNoNetwork();

  late Harness h;
  late OpenAiProvider provider;

  Future<void> start({RetryPolicy retryPolicy = RetryPolicy.none, List<AiModelInfo> live = const []}) async {
    h = await Harness.start(provider: AiProviderId.openai, retryPolicy: retryPolicy);
    provider = OpenAiProvider(transport: h.transport, clock: h.clock, liveModels: live);
  }

  tearDown(() => h.close());

  /// Sends [prepared] with a ticket for it, the server answering [reply].
  Future<LlmResponse> sendWith(PreparedRequest prepared, FakeReply reply) {
    h.server.enqueue(reply);
    return provider.send(h.key(), prepared, ticketFor([prepared]));
  }

  group('golden requests', () {
    Future<void> golden(String name, String model, LlmRequest request) async {
      final prepared = provider.prepare(model, request);
      await sendWith(prepared, replyFromFixture(_p, 'success'));
      final hit = h.server.hits.single;
      expect(hit.providerHost, 'api.openai.com');
      expect(hit.sha256, prepared.sha256, reason: 'the exact prepared bytes are sent');
      expectGoldenRequest(_p, name, hit, ApiKeyHeader.bearer);
    }

    test('text-only on a model without JSON mode: schema in the system prompt', () async {
      await start();
      await golden('text_only', 'gpt-3.5-turbo', cleanupRequest());
    });

    test('text + audio: input_audio WAV parts with labels, no response_format', () async {
      await start();
      await golden('text_audio', 'gpt-audio-mini', emotionRequest());
    });

    test('schema mode: strict json_schema, max_completion_tokens, store false', () async {
      await start();
      await golden('schema', 'gpt-4.1-mini', cleanupRequest());
    });

    test('schema mode on a reasoning model: no temperature; non-strict for an optional property', () async {
      await start();
      await golden('schema_reasoning', 'gpt-5-mini', emotionRequest(schema: emotionSchema()).withTextOnly());
    });

    test('JSON mode without schema for a model listed with jsonObject only', () async {
      await start(live: const [
        AiModelInfo(id: 'gpt-json-only', displayName: 'JSON only', caps: ProviderCapabilities(jsonObject: true)),
      ]);
      final prepared = provider.prepare('gpt-json-only', cleanupRequest());
      final body = jsonDecode(utf8.decode(prepared.bytes)) as Map<String, Object?>;
      expect(body['response_format'], {'type': 'json_object'});
      final system = ((body['messages']! as List<Object?>).first! as Map<String, Object?>)['content']! as String;
      expect(system, contains('JSON Schema'));
      expect(system, contains('"items"'));
    });
  });

  group('prepare', () {
    test('is pure and deterministic, with no key header and the chat path', () async {
      await start();
      final a = provider.prepare('gpt-4.1-mini', cleanupRequest());
      final b = provider.prepare('gpt-4.1-mini', cleanupRequest());
      expect(a.sha256, b.sha256);
      expect(a.path, '/v1/chat/completions');
      expect(a.host, 'api.openai.com');
      expect(a.headers.keys, ['content-type']);
      expect(a.contractId, 'dv.cleanup.v1');
      expect(h.server.hits, isEmpty);
    });

    test('refuses audio on a text-only model', () async {
      await start();
      expect(() => provider.prepare('gpt-4.1-mini', emotionRequest()), throwsArgumentError);
      expect(() => provider.prepare('unknown-model', emotionRequest()), throwsArgumentError);
    });

    test('refuses a body above the model limit', () async {
      await start(live: const [
        AiModelInfo(id: 'tiny', displayName: 'Tiny', caps: ProviderCapabilities(audioInput: true, maxRequestBytes: 512)),
      ]);
      expect(() => provider.prepare('tiny', emotionRequest()), throwsArgumentError);
    });

    test('rejects a transport of another provider', () async {
      await start();
      final other = HttpTransport(provider: AiProviderId.gemini);
      addTearDown(other.close);
      expect(() => OpenAiProvider(transport: other), throwsArgumentError);
    });

    test('reasoning families take no temperature', () {
      expect(OpenAiProvider.isReasoningModel('gpt-5-mini'), isTrue);
      expect(OpenAiProvider.isReasoningModel('o4-mini'), isTrue);
      expect(OpenAiProvider.isReasoningModel('o3'), isTrue);
      expect(OpenAiProvider.isReasoningModel('gpt-5-chat-latest'), isFalse);
      expect(OpenAiProvider.isReasoningModel('gpt-4.1'), isFalse);
      expect(OpenAiProvider.isReasoningModel('omni-moderation-latest'), isFalse);
    });
  });

  group('responses', () {
    test('success: the content text, usage and stop', () async {
      await start();
      final req = cleanupRequest();
      final res = await sendWith(provider.prepare('gpt-4.1-mini', req), replyFromFixture(_p, 'success'));
      expect(res.finish, FinishReason.stop);
      expect(res.usage, const LlmUsage(inputTokens: 212, outputTokens: 38));
      expect(res.attempts, 1);
      final obj = extractJsonObject(res.json);
      expect(req.schema.validate(obj), isEmpty);
      expect((obj['items']! as List<Object?>).length, 2);
      expect(res.toString(), isNot(contains('lighthouse')));
    });

    test('success with content as text parts is joined', () async {
      await start();
      final req = cleanupRequest();
      final res = await sendWith(provider.prepare('gpt-4.1-mini', req), replyFromFixture(_p, 'success_parts'));
      expect(req.schema.validate(extractJsonObject(res.json)), isEmpty);
    });

    test('invalid JSON comes back as text and fails local extraction (D-51)', () async {
      await start();
      final res = await sendWith(provider.prepare('gpt-4.1-mini', cleanupRequest()), replyFromFixture(_p, 'invalid_json'));
      expect(res.finish, FinishReason.stop);
      expect(() => extractJsonObject(res.json), throwsA(isA<JsonExtractException>()));
    });

    test('schema-invalid JSON comes back as text and fails the schema (D-51)', () async {
      await start();
      final req = cleanupRequest();
      final res = await sendWith(provider.prepare('gpt-4.1-mini', req), replyFromFixture(_p, 'schema_invalid'));
      final violations = req.schema.validate(extractJsonObject(res.json));
      expect(violations, containsAll([
        const SchemaViolation('/items/0/confidence', SchemaViolationKind.aboveMaximum),
        const SchemaViolation('/items/0/mood', SchemaViolationKind.additionalProperty),
      ]));
    });

    test('length truncation: partial text with finish length and usage', () async {
      await start();
      final res = await sendWith(provider.prepare('gpt-4.1-mini', cleanupRequest()), replyFromFixture(_p, 'length'));
      expect(res.finish, FinishReason.length);
      expect(res.usage, const LlmUsage(inputTokens: 212, outputTokens: 1200));
      expect(() => extractJsonObject(res.json), throwsA(isA<JsonExtractException>()));
    });

    final failures = <String, Matcher>{
      'refusal': isA<AiContentBlocked>(),
      'content_filter': isA<AiContentBlocked>(),
      'malformed_envelope': isA<AiMalformedResponse>(),
      'missing_choices': isA<AiMalformedResponse>(),
      'error_400': isA<AiProviderError>().having((e) => e.status, 'status', 400),
      'error_400_context': isA<AiRequestTooLarge>(),
      'error_401': isA<AiKeyInvalid>(),
      'error_403': isA<AiKeyInvalid>(),
      'error_403_region': isA<AiProviderError>().having((e) => e.status, 'status', 403),
      'error_404': isA<AiModelUnavailable>(),
      'error_413': isA<AiRequestTooLarge>(),
      'error_429_rate': isA<AiRateLimited>().having((e) => e.retryAfter, 'retryAfter', const Duration(seconds: 20)),
      'error_429_quota': isA<AiQuotaExceeded>(),
      'error_500': isA<AiProviderError>().having((e) => e.status, 'status', 500),
    };
    for (final MapEntry(key: name, value: matcher) in failures.entries) {
      test('$name maps to its failure', () async {
        await start();
        final prepared = provider.prepare('gpt-4.1-mini', cleanupRequest());
        await expectLater(sendWith(prepared, replyFromFixture(_p, name)), throwsA(matcher));
        expect(h.server.hits, hasLength(1));
      });
    }

    test('a quota 429 is not retried; a rate 429 is (identical bytes)', () async {
      await start(retryPolicy: const RetryPolicy());
      final prepared = provider.prepare('gpt-4.1-mini', cleanupRequest());
      await expectLater(sendWith(prepared, replyFromFixture(_p, 'error_429_quota')), throwsA(isA<AiQuotaExceeded>()));
      expect(h.server.hits, hasLength(1));

      h.server.enqueueAll([replyFromFixture(_p, 'error_429_rate'), replyFromFixture(_p, 'error_429_rate')]);
      final res = await sendWith(prepared, replyFromFixture(_p, 'success'));
      expect(res.attempts, 3);
      expect(h.server.hits.skip(1).map((x) => x.sha256).toSet(), {prepared.sha256});
    });

    test('a body the ticket does not cover is refused before connecting', () async {
      await start();
      final prepared = provider.prepare('gpt-4.1-mini', cleanupRequest());
      final other = provider.prepare('gpt-4.1-mini', cleanupRequest(maxOutputTokens: 99));
      await expectLater(provider.send(h.key(), prepared, ticketFor([other])), throwsA(isA<AiNotConsented>()));
      expect(h.server.hits, isEmpty);
    });
  });

  group('models', () {
    test('listModels parses the list: chat models only, curated capabilities win', () async {
      await start();
      h.server.enqueue(FakeReply.json(200, readFixture(_p, 'models.json')));
      final models = await provider.listModels(h.key(), probeConsent(AiProviderId.openai));
      expect(models.map((m) => m.id), ['gpt-3.5-turbo', 'gpt-4.1-mini', 'gpt-4o', 'gpt-4o-audio-preview', 'gpt-5-mini', 'o4-mini']);
      final byId = {for (final m in models) m.id: m};
      expect(byId['gpt-4.1-mini']!.caps, OpenAiProvider.curated.firstWhere((m) => m.id == 'gpt-4.1-mini').caps);
      expect(byId['gpt-4.1-mini']!.displayName, 'GPT-4.1 mini');
      expect(byId['gpt-4.1-mini']!.curated, isFalse);
      expect(byId['gpt-4o']!.caps.jsonSchema, isTrue);
      expect(byId['gpt-4o-audio-preview']!.caps.audioInput, isTrue);
      expect(byId['gpt-4o-audio-preview']!.caps.jsonSchema, isFalse);
      expect(byId['gpt-3.5-turbo']!.caps, ProviderCapabilities.conservative);

      final hit = h.server.hits.single;
      expect(hit.method, 'GET');
      expect(hit.path, '/v1/models');
      expect(hit.body, isEmpty);
      expect(goldenOf(hit, ApiKeyHeader.bearer)['headers'], {'authorization': 'Bearer <redacted>', 'user-agent': 'Danaview/1.0.0'});

      expect(provider.capabilitiesOf('gpt-4o').jsonSchema, isTrue, reason: 'live list after the curated list');
      expect(provider.capabilitiesOf('gpt-5-mini'), OpenAiProvider.curated.first.caps);
      expect(provider.capabilitiesOf('never-heard-of-it'), ProviderCapabilities.conservative);
    });

    test('testKey: valid with the models; 401 rejected as key invalid', () async {
      await start();
      h.server.enqueue(FakeReply.json(200, readFixture(_p, 'models.json')));
      final ok = await provider.testKey(h.key(), probeConsent(AiProviderId.openai));
      expect(ok, isA<KeyValid>().having((k) => k.models.length, 'models', 6));

      h.server.enqueue(replyFromFixture(_p, 'error_401'));
      final bad = await provider.testKey(h.key(), probeConsent(AiProviderId.openai));
      expect(bad, isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiKeyInvalid>()));

      h.server.enqueue(replyFromFixture(_p, 'error_429_quota'));
      final quota = await provider.testKey(h.key(), probeConsent(AiProviderId.openai));
      expect(quota, isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiQuotaExceeded>()));
    });

    test('testKey: an unreadable list or another provider\'s consent is rejected', () async {
      await start();
      h.server.enqueue(replyFromFixture(_p, 'malformed_envelope'));
      expect(await provider.testKey(h.key(), probeConsent(AiProviderId.openai)),
          isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiMalformedResponse>()));
      expect(await provider.testKey(h.key(), probeConsent(AiProviderId.gemini)),
          isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiNotConsented>()));
      expect(h.server.hits, hasLength(1));
    });

    test('curated models carry ids, names and audio and schema flags', () {
      expect(OpenAiProvider.curated.every((m) => m.curated), isTrue);
      expect(OpenAiProvider.curated.where((m) => m.caps.audioInput).map((m) => m.id), ['gpt-audio-mini', 'gpt-audio']);
      expect(OpenAiProvider.curated.where((m) => m.caps.jsonSchema).map((m) => m.id), ['gpt-5-mini', 'gpt-5', 'gpt-4.1-mini']);
    });
  });

  group('schema helpers', () {
    test('isStrictCompatible needs closed objects with every property required', () {
      expect(isStrictCompatible(strictSchema().schema), isTrue);
      expect(isStrictCompatible(emotionSchema().schema), isFalse);
      expect(isStrictCompatible({'type': 'object', 'properties': {'a': {'type': 'string'}}, 'required': ['a']}), isFalse);
    });

    test('stripKeywords drops keywords but keeps properties of the same name', () {
      final out = stripKeywords({
        'type': 'object',
        'properties': {
          'maxLength': {'type': 'string', 'maxLength': 3},
        },
        'maxLength': 1,
      }, {'maxLength'});
      expect(out, {
        'type': 'object',
        'properties': {
          'maxLength': {'type': 'string'},
        },
      });
    });
  });
}

extension on LlmRequest {
  /// The same request without its audio parts.
  LlmRequest withTextOnly() => LlmRequest(
        contractId: contractId,
        system: system,
        parts: parts.whereType<LlmTextPart>().toList(),
        schema: schema,
        temperature: temperature,
        maxOutputTokens: maxOutputTokens,
      );
}
