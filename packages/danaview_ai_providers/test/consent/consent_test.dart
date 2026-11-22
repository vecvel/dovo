// OWNER: AIS-08
//
// Consent (D-45, §3.6, ARCH v1.2 §7.2): disclosures built from the prepared bytes, the ticket that
// carries exactly their hashes for one provider, and probe consent.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

PreparedRequest _req(String text, {AiProviderId provider = AiProviderId.openai}) =>
    PreparedRequest.json(provider: provider, modelId: 'm', path: '/v1/chat/completions', json: {'t': text});

AiSendDisclosure _disclosure(List<PreparedRequest> requests, {AiProviderId provider = AiProviderId.openai}) =>
    AiSendDisclosure.forRequests(
      provider: provider,
      model: 'm',
      actionLabel: 'Clean up captions',
      requests: requests,
      items: 12,
      characters: 340,
      estInputTokens: TokenEstimate.of(120),
      maxOutputTokens: 2000,
    );

void main() {
  installNoNetwork();

  test('forRequests takes hashes and byte totals from the requests themselves', () {
    final a = _req('batch one');
    final b = _req('batch two');
    final d = _disclosure([a, b]);
    expect(d.payloadSha256, [a.sha256, b.sha256]);
    expect(d.totalBytes, a.bytes.length + b.bytes.length);
    expect(d.requests, 2);
    expect(d.host, 'api.openai.com');
    expect(() => d.payloadSha256.add('x'), throwsUnsupportedError);
  });

  test('forRequests refuses no requests, another provider, or the same body twice', () {
    expect(() => _disclosure(const []), throwsArgumentError);
    expect(() => _disclosure([_req('a', provider: AiProviderId.xai)]), throwsArgumentError);
    final a = _req('same');
    expect(() => _disclosure([a, _req('same')]), throwsArgumentError);
  });

  test('a disclosure needs well-formed hashes and non-negative counts', () {
    AiSendDisclosure make({List<String>? hashes, int items = 1, int audioBytes = 0}) => AiSendDisclosure(
          provider: AiProviderId.gemini,
          model: 'g',
          actionLabel: 'x',
          items: items,
          characters: 1,
          estInputTokens: TokenEstimate.of(1),
          maxOutputTokens: 1,
          audioBytes: audioBytes,
          payloadSha256: hashes ?? ['a' * 64],
          totalBytes: 1,
        );
    expect(make().host, 'generativelanguage.googleapis.com');
    expect(() => make(hashes: const []), throwsArgumentError);
    expect(() => make(hashes: ['A' * 64]), throwsArgumentError);
    expect(() => make(hashes: ['a' * 63]), throwsArgumentError);
    expect(() => make(hashes: ['a' * 64, 'a' * 64]), throwsArgumentError);
    expect(() => make(items: -1), throwsArgumentError);
    expect(() => make(audioBytes: -1), throwsArgumentError);
  });

  test('accepting gives a ticket for exactly the disclosed hashes and provider', () {
    final a = _req('one');
    final b = _req('two');
    final at = DateTime.utc(2026, 11, 23, 10);
    final consent = AiSendConsent.accepted(_disclosure([a]), at);
    final ticket = consent.ticket;
    expect(ticket.provider, AiProviderId.openai);
    expect(ticket.hashes, {a.sha256});
    expect(ticket.acceptedAt, at);
    expect(ticket.covers(AiProviderId.openai, a.sha256), isTrue);
    expect(ticket.covers(AiProviderId.openai, b.sha256), isFalse);
    expect(ticket.covers(AiProviderId.openrouter, a.sha256), isFalse);
    expect(AiSendTicket.of(consent).hashes, ticket.hashes);
    expect(() => ticket.hashes.add(b.sha256), throwsUnsupportedError);
    expect(ticket.toString(), isNot(contains(a.sha256)));
  });

  test('probe consent names provider, host and kind', () {
    final c = ProviderProbeConsent.accepted(
      ProviderProbeDisclosure(provider: AiProviderId.anthropic, kind: ProviderProbeKind.listModels),
      DateTime.utc(2026),
    );
    expect(c.provider, AiProviderId.anthropic);
    expect(c.disclosure.host, 'api.anthropic.com');
    expect(c.disclosure.kind, ProviderProbeKind.listModels);
  });
}
