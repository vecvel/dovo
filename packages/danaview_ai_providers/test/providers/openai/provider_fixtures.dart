// OWNER: AIS-09
//
// Shared helpers of the provider adapter tests (AI_STUDIO_PLAN §3.10, AIS-09): hand-written
// fixtures under test/fixtures/providers/<provider>/, the contract requests the golden fixtures
// describe, a tiny deterministic WAV, and golden request capture (method, path, headers with the
// key redacted, canonical body JSON) through the real transport to the loopback fake server.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:danaview_ai_providers/testing.dart';
import 'package:test/test.dart';

import '../../transport/transport_harness.dart';

/// The fixture directory of [provider].
String fixtureDir(String provider) => 'test/fixtures/providers/$provider';

/// The JSON of fixture [name] (relative to [fixtureDir]).
Map<String, Object?> readFixture(String provider, String name) =>
    jsonDecode(File('${fixtureDir(provider)}/$name').readAsStringSync()) as Map<String, Object?>;

/// A scripted reply from a response fixture: `{"status", "headers"?, "body"}` where a string body
/// is sent as raw text and anything else as JSON.
FakeReply replyFromFixture(String provider, String name) {
  final f = readFixture(provider, 'responses/$name.json');
  final status = f['status']! as int;
  final headers = {for (final e in ((f['headers'] as Map<String, Object?>?) ?? const {}).entries) e.key: '${e.value}'};
  final body = f['body'];
  if (body is String) return FakeReply.bytes(status, utf8.encode(body), headers: {'content-type': 'text/html', ...headers});
  return FakeReply.json(status, body, headers: headers);
}

/// A 16 kHz mono s16 WAV of eight samples (60 bytes), the same bytes every run.
Uint8List tinyWav() {
  const samples = [0, 1200, -1200, 2400, -2400, 1200, -1200, 0];
  final data = ByteData(44 + samples.length * 2);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      data.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + samples.length * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 16000, Endian.little);
  data.setUint32(28, 32000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, samples.length * 2, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    data.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return data.buffer.asUint8List();
}

/// A clean-up style schema that meets strict mode (every object closed, all properties required).
JsonSchemaSpec strictSchema() => JsonSchemaSpec(name: 'dv_cleanup_v1', schema: {
      'type': 'object',
      'additionalProperties': false,
      'required': ['items'],
      'properties': {
        'items': {
          'type': 'array',
          'maxItems': 50,
          'items': {
            'type': 'object',
            'additionalProperties': false,
            'required': ['id', 'text', 'confidence'],
            'properties': {
              'id': {'type': 'string', 'maxLength': 8},
              'text': {'type': 'string', 'maxLength': 400},
              'confidence': {'type': 'number', 'minimum': 0, 'maximum': 1},
            },
          },
        },
      },
    });

/// An emotion style schema with an enum and an optional nullable note (not strict-compatible).
JsonSchemaSpec emotionSchema() => JsonSchemaSpec(name: 'dv_emotion_v1', schema: {
      'type': 'object',
      'additionalProperties': false,
      'required': ['items'],
      'properties': {
        'items': {
          'type': 'array',
          'minItems': 1,
          'items': {
            'type': 'object',
            'additionalProperties': false,
            'required': ['id', 'label', 'confidence'],
            'properties': {
              'id': {'type': 'string'},
              'label': {
                'type': 'string',
                'enum': ['neutral', 'happy', 'sad', 'angry'],
              },
              'confidence': {'type': 'number', 'minimum': 0, 'maximum': 1},
              'note': {
                'type': ['string', 'null'],
                'description': 'Optional reason, at most one sentence.',
              },
            },
          },
        },
      },
    });

/// The caption input of the fixtures: data in fields with short ids (D-51).
const String captionInput = '{"items":[{"id":"c1","text":"$captionText"},{"id":"c2","text":"bring the lantern"}]}';

/// A text-only clean-up request.
LlmRequest cleanupRequest({JsonSchemaSpec? schema, int maxOutputTokens = 1200}) => LlmRequest(
      contractId: 'dv.cleanup.v1',
      system: 'Fix punctuation and casing of each caption. Keep the words.',
      parts: const [LlmPart.text(captionInput)],
      schema: schema ?? strictSchema(),
      maxOutputTokens: maxOutputTokens,
    );

/// An emotion request with one labelled clip per cue (D-50).
LlmRequest emotionRequest({JsonSchemaSpec? schema}) => LlmRequest(
      contractId: 'dv.emotion.v1',
      system: 'Label the emotion of each caption from its text and its audio clip.',
      parts: [
        const LlmPart.text(captionInput),
        LlmPart.wavAudio(tinyWav(), label: 'c1'),
        LlmPart.wavAudio(tinyWav(), label: 'c2'),
      ],
      schema: schema ?? emotionSchema(),
      maxOutputTokens: 800,
    );

/// What the fake server received for one request, as a golden: method, path, the headers a
/// provider cares about (transport framing removed) with the key redacted, and the body JSON.
/// Fails the test when the key shows up anywhere but its own header.
Map<String, Object?> goldenOf(FakeHit hit, ApiKeyHeader keyHeader) {
  expect(hit.uri.toString(), isNot(contains(secretKey)));
  expect(hit.path.toLowerCase(), isNot(contains('key=')));
  expect(utf8.decode(hit.body, allowMalformed: true), isNot(contains(secretKey)));
  final headers = <String, Object?>{};
  for (final e in hit.headers.entries) {
    if (const {'host', 'content-length', 'accept-encoding'}.contains(e.key)) continue;
    if (e.key == keyHeader.name) {
      expect(e.value, keyHeader.valueFor(secretKey));
      headers[e.key] = keyHeader.valueFor('<redacted>');
    } else {
      expect(e.value, isNot(contains(secretKey)), reason: 'the key went into ${e.key}');
      headers[e.key] = e.value;
    }
  }
  return {
    'method': hit.method,
    'path': hit.path,
    'headers': Map.fromEntries(headers.entries.toList()..sort((a, b) => a.key.compareTo(b.key))),
    'body': hit.body.isEmpty ? null : jsonDecode(utf8.decode(hit.body)),
  };
}

/// Compares [hit] with the golden request fixture [name]; the body must be byte-identical to the
/// fixture's JSON re-encoded (key order included). With `DANAVIEW_UPDATE_GOLDENS=1` the fixture is
/// rewritten instead (then reviewed by hand against the provider's API reference).
void expectGoldenRequest(String provider, String name, FakeHit hit, ApiKeyHeader keyHeader) {
  final actual = goldenOf(hit, keyHeader);
  final file = File('${fixtureDir(provider)}/requests/$name.json');
  if (Platform.environment['DANAVIEW_UPDATE_GOLDENS'] == '1') {
    file
      ..createSync(recursive: true)
      ..writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(actual)}\n');
    return;
  }
  final golden = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  expect(actual['method'], golden['method']);
  expect(actual['path'], golden['path']);
  expect(actual['headers'], golden['headers']);
  expect(actual['body'], golden['body']);
  expect(utf8.decode(hit.body), jsonEncode(golden['body']), reason: 'body bytes differ from the canonical fixture JSON');
}
