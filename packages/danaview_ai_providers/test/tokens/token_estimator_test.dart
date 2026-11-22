// OWNER: AIS-08
//
// TokenEstimator (D-49) on a hand-made corpus (Latin, CJK, Hangul, Arabic, Devanagari, emoji, mixed),
// `estimator_corpus.json`. Its texts were written for this test. Each entry records the characters
// per D-49 class (Latin, one-token-per-character CJK/kana/Hangul/emoji, other scripts), counted by a
// separate classifier by Unicode character name (not shipped). The test checks the estimator
// against the D-49 arithmetic on those counts, within ±25 %.
//
// `tokenizerReference` holds measured counts from a real provider tokenizer. None is available
// offline and none may be downloaded, so the entries are null and that check is skipped with a
// reason; AIS-40 (live validation) fills them from provider-reported usage.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

Uint8List _wav({required int seconds, int byteRate = 32000}) {
  final data = seconds * byteRate;
  final b = ByteData(44 + data);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, 36 + data, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little); // PCM
  b.setUint16(22, 1, Endian.little); // mono
  b.setUint32(24, byteRate ~/ 2, Endian.little); // sample rate
  b.setUint32(28, byteRate, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, data, Endian.little);
  return b.buffer.asUint8List();
}

void main() {
  installNoNetwork();
  const estimator = TokenEstimator();
  final corpus = (jsonDecode(File('test/tokens/estimator_corpus.json').readAsStringSync()) as List<Object?>).cast<Map<String, Object?>>();

  test('the corpus covers every script class of D-49', () {
    expect(corpus.map((e) => e['id']), containsAll(['latin-en', 'cjk-zh', 'cjk-ja', 'hangul-ko', 'arabic', 'devanagari', 'emoji', 'mixed']));
  });

  group('within ±25 % of the D-49 rule counts', () {
    for (final e in corpus) {
      test('${e['id']}', () {
        final latin = e['latin']! as int;
        final dense = e['dense']! as int;
        final other = e['other']! as int;
        final reference = (latin / 4).ceil() + dense + (other / 2.5).ceil();
        final estimate = estimator.textTokens(e['text']! as String);
        expect(estimate, inInclusiveRange((reference * 0.75).floor(), (reference * 1.25).ceil()));
        expect(estimate, reference, reason: 'the classifier agrees with the independent character count');
      });
    }
  });

  group('within ±25 % of measured tokenizer counts', () {
    for (final e in corpus) {
      final reference = e['tokenizerReference'] as int?;
      test(
        '${e['id']}',
        () {
          final estimate = estimator.textTokens(e['text']! as String);
          expect(estimate, inInclusiveRange((reference! * 0.75).floor(), (reference * 1.25).ceil()));
        },
        skip: reference == null ? 'owner item: no measured tokenizer count yet (AIS-40 records them from live usage)' : false,
      );
    }
  });

  test('script rules: 4 Latin chars, 1 CJK char, 2.5 other chars per token; joiners free', () {
    expect(estimator.textTokens(''), 0);
    expect(estimator.textTokens('abcd' * 10), 10);
    expect(estimator.textTokens('漢字かなカナ한글'), 8);
    expect(estimator.textTokens('مرحبا'), 2); // 5 / 2.5
    expect(estimator.textTokens('👩‍💻'), 2, reason: 'ZWJ is free');
    expect(estimator.textTokens('❤️'), 1, reason: 'variation selector is free');
  });

  test('estimates are ranges of ±25 %', () {
    final e = estimator.estimateText('abcd' * 100);
    expect(e, const TokenEstimate(tokens: 100, low: 75, high: 125));
    expect(TokenEstimate.of(10) + TokenEstimate.of(10), const TokenEstimate(tokens: 20, low: 14, high: 26));
  });

  test('a request adds overhead, system prompt, schema and audio at the provider rate', () {
    final schema = JsonSchemaSpec(name: 's', schema: {'type': 'object'});
    final system = 'abcd' * 25; // 25 tokens
    final text = LlmRequest(contractId: 'c', system: system, parts: [LlmPart.text('abcd' * 5)], schema: schema, maxOutputTokens: 10);
    final schemaTokens = estimator.textTokens(jsonEncode(schema.schema));
    expect(estimator.estimateRequest(text).tokens, 16 + 25 + schemaTokens + 5);

    final audio = LlmRequest(contractId: 'c', system: system, parts: [LlmPart.wavAudio(_wav(seconds: 3))], schema: schema, maxOutputTokens: 10);
    expect(estimator.estimateRequest(audio, provider: AiProviderId.gemini).tokens, 16 + 25 + schemaTokens + 96);
    expect(estimator.estimateRequest(audio).tokens, 16 + 25 + schemaTokens + 96, reason: 'fallback rate');
  });

  test('WAV duration comes from the header, with a 16 kHz mono fallback', () {
    expect(TokenEstimator.wavDurationUs(_wav(seconds: 2)), 2000000);
    expect(TokenEstimator.wavDurationUs(_wav(seconds: 1, byteRate: 64000)), 1000000);
    expect(TokenEstimator.wavDurationUs(Uint8List(16000)), 500000);
    expect(estimator.audioTokens(1500000, provider: AiProviderId.gemini), 48);
  });
}
