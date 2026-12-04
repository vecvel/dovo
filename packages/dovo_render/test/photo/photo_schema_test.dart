// OWNER: VED-02
//
// `schema/photo.v1.schema.json` is the normative `.dvphoto` body schema (ARCH v1.2 §5.7): the
// canonical fixtures and the encodings of seeded random recipes validate against it, and it rejects
// malformed bodies.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:json_schema/json_schema.dart';
import 'package:dovo_render/photo.dart';
import 'package:dovo_render/testing.dart' show randomRecipe;

void main() {
  final raw = jsonDecode(File('schema/photo.v1.schema.json').readAsStringSync()) as Map<String, Object?>;
  final schema = JsonSchema.create(raw, schemaVersion: SchemaVersion.draft2020_12);
  const codec = PhotoRecipeCodec();

  void expectValid(Object? json, String label) {
    final result = schema.validate(json);
    expect(result.isValid, isTrue, reason: '$label:\n${result.errors.take(10).join('\n')}');
  }

  test('draft 2020-12, closed body object requiring id and source', () {
    expect(raw[r'$schema'], 'https://json-schema.org/draft/2020-12/schema');
    expect(raw['required'], ['id', 'source']);
    expect(raw['additionalProperties'], isFalse);
  });

  test('the schema lists the body keys in the canonical encoding order', () {
    final r = codec.decode(File('test_fixtures/photos/kitchen_sink.dvphoto').readAsStringSync().split('\n')[1]).recipe;
    final keys = codec.toJson(r).keys.toList();
    final order = (raw['properties']! as Map<String, Object?>).keys.toList();
    expect(keys, order.where(keys.contains).toList());
  });

  group('canonical fixtures validate', () {
    for (final name in ['minimal.dvphoto', 'media_ref.dvphoto', 'kitchen_sink.dvphoto']) {
      test(name, () {
        final body = File('test_fixtures/photos/$name').readAsStringSync().split('\n')[1];
        expectValid(jsonDecode(body), name);
      });
    }
  });

  test('encodings of 300 random recipes validate', () {
    for (var seed = 0; seed < 300; seed++) {
      expectValid(codec.toJson(randomRecipe(seed)), 'seed $seed');
    }
  });

  test('malformed bodies are rejected', () {
    final good = codec.toJson(randomRecipe(3));
    Map<String, Object?> with_(String key, Object? value) => {...good, key: value};
    final bad = <String, Object?>{
      'misspelled key': with_('tones', {'exp': 1}),
      'raw path source': with_('source', {'ref': {'kind': 'path', 'id': '/var/mobile/DCIM/IMG_0001.JPG'}}),
      'library id without fe_': with_('source', {'ref': {'kind': 'library', 'id': 'x1'}}),
      'exposure out of range': with_('tone', {'exp': 7}),
      'unknown aspect': with_('geom', {'aspect': '5:7'}),
      'nine masks': with_('masks', [
        for (var i = 0; i < 9; i++) {'id': 'mk_$i', 't': 'radial', 'g': {'cx': 0.5, 'cy': 0.5, 'rx': 0.1, 'ry': 0.1}},
      ]),
      'radial without radius': with_('masks', [
        {'id': 'mk_1', 't': 'radial', 'g': {'cx': 0.5, 'cy': 0.5}},
      ]),
      'empty tone group': with_('tone', <String, Object?>{}),
      'curve with one point': with_('curves', {'rgb': [[0, 0]]}),
      'default export format written': with_('export', {'fmt': 'jpeg'}),
      'bad id': with_('id', 'photo-1'),
    };
    for (final e in bad.entries) {
      expect(schema.validate(e.value).isValid, isFalse, reason: e.key);
    }
    expect(schema.validate(<String, Object?>{'id': 'ph_X'}).isValid, isFalse, reason: 'no source');
  });
}
