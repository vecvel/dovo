// OWNER: AIS-08
//
// FakeLlmProvider (§3.10): deterministic prepare, the ticket enforced like the transport, scripted
// replies and failures, key tests, capabilities.

import 'dart:typed_data';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

LlmRequest _req(String text, {bool audio = false}) => LlmRequest(
      contractId: 'dv.cleanup.v1',
      system: 'Fix punctuation.',
      parts: [LlmPart.text(text), if (audio) LlmPart.wavAudio(Uint8List(64), label: 'c1')],
      schema: JsonSchemaSpec(name: 'out', schema: {'type': 'object'}),
      maxOutputTokens: 200,
    );

AiSendTicket _ticket(FakeLlmProvider p, List<PreparedRequest> rs) => AiSendConsent.accepted(
      AiSendDisclosure.forRequests(
        provider: p.id,
        model: 'fake-model',
        actionLabel: 'Clean up',
        requests: rs,
        items: 1,
        characters: 1,
        estInputTokens: TokenEstimate.of(1),
        maxOutputTokens: 200,
      ),
      DateTime.utc(2026),
    ).ticket;

void main() {
  installNoNetwork();
  final key = ApiKey('fake-key-0000');

  test('prepare is deterministic and records what was prepared', () {
    final p = FakeLlmProvider();
    final a = p.prepare('fake-model', _req('hello'));
    final b = p.prepare('fake-model', _req('hello'));
    expect(a.sha256, b.sha256);
    expect(p.prepare('fake-model', _req('hello!')).sha256, isNot(a.sha256));
    expect(p.prepared, hasLength(3));
    expect(a.provider, AiProviderId.gemini);
    expect(a.contractId, 'dv.cleanup.v1');
  });

  test('audio only on audio models; unknown models are conservative', () {
    final p = FakeLlmProvider();
    expect(p.prepare('fake-model', _req('x', audio: true)).bytes, isNotEmpty);
    expect(p.capabilitiesOf('who-knows'), ProviderCapabilities.conservative);
    expect(() => p.prepare('who-knows', _req('x', audio: true)), throwsArgumentError);
  });

  test('send enforces the ticket like the transport', () async {
    final p = FakeLlmProvider()..enqueueJson({'items': <Object?>[]}, usage: const LlmUsage(inputTokens: 3, outputTokens: 1));
    final seen = p.prepare('fake-model', _req('seen'));
    final unseen = p.prepare('fake-model', _req('unseen'));
    await expectLater(p.send(key, unseen, _ticket(p, [seen])), throwsA(isA<AiNotConsented>()));
    expect(p.sent, isEmpty);
    final res = await p.send(key, seen, _ticket(p, [seen]));
    expect(res.json, '{"items":[]}');
    expect(res.usage?.totalTokens, 4);
    expect(p.sent.single.sha256, seen.sha256);
  });

  test('scripted failures, delays and cancellation', () async {
    final p = FakeLlmProvider()
      ..enqueueFailure(const AiRateLimited(retryAfter: Duration(seconds: 2)))
      ..enqueueJson({}, delay: const Duration(seconds: 30));
    final r = p.prepare('fake-model', _req('x'));
    final t = _ticket(p, [r]);
    await expectLater(p.send(key, r, t), throwsA(isA<AiRateLimited>()));
    final cancel = CancelToken();
    final pending = p.send(key, r, t, cancel: cancel);
    cancel.cancel();
    await expectLater(pending, throwsA(isA<AiCancelled>()));
    p.onSend = (prepared) => const LlmResponse(json: '{"x":1}', finish: FinishReason.length);
    expect((await p.send(key, r, t)).finish, FinishReason.length);
  });

  test('key tests and model lists use the probe consent', () async {
    final p = FakeLlmProvider(id: AiProviderId.openai);
    final consent =
        ProviderProbeConsent.accepted(ProviderProbeDisclosure(provider: AiProviderId.openai, kind: ProviderProbeKind.testKey), DateTime.utc(2026));
    expect(await p.testKey(key, consent), isA<KeyValid>().having((k) => k.models, 'models', p.curatedModels));
    p.keyCheck = const KeyRejected(AiKeyInvalid());
    expect(await p.testKey(key, consent), isA<KeyRejected>());
    await expectLater(p.listModels(key, consent), throwsA(isA<AiKeyInvalid>()));
    final other =
        ProviderProbeConsent.accepted(ProviderProbeDisclosure(provider: AiProviderId.xai, kind: ProviderProbeKind.testKey), DateTime.utc(2026));
    expect(await p.testKey(key, other), isA<KeyRejected>().having((k) => k.failure, 'failure', isA<AiNotConsented>()));
    expect(p.probes, hasLength(3));
  });
}
