// OWNER: AIS-08
//
// json_schema_lite (D-51 step 2): the contract subset (object, array, string maxLength/enum, number
// min/max, integer, required, additionalProperties false) validates; anything outside the subset
// is refused when the schema is built.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

final _cleanup = JsonSchemaSpec(name: 'dv_cleanup_v1', schema: {
  'type': 'object',
  'properties': {
    'items': {
      'type': 'array',
      'maxItems': 3,
      'items': {
        'type': 'object',
        'properties': {
          'id': {'type': 'string', 'maxLength': 8},
          'text': {'type': 'string', 'maxLength': 10},
          'label': {'type': 'string', 'enum': ['happy', 'sad']},
          'confidence': {'type': 'number', 'minimum': 0, 'maximum': 1},
          'count': {'type': 'integer', 'minimum': 1},
          'note': {
            'type': ['string', 'null'],
          },
        },
        'required': ['id', 'text'],
        'additionalProperties': false,
      },
    },
  },
  'required': ['items'],
  'additionalProperties': false,
});

void main() {
  installNoNetwork();

  test('a valid reply has no violations', () {
    expect(
      _cleanup.validate({
        'items': [
          {'id': 'c1', 'text': 'Hello', 'label': 'happy', 'confidence': 0.5, 'count': 2, 'note': null},
          {'id': 'c2', 'text': 'Hi', 'count': 3.0},
        ],
      }),
      isEmpty,
    );
  });

  test('each rule reports its path and kind', () {
    final v = _cleanup.validate({
      'items': [
        {'text': 'way too long text', 'label': 'angry', 'confidence': 1.5, 'count': 0, 'extra': 1},
        {'id': 7, 'text': 'ok', 'confidence': -0.1, 'count': 1.5, 'note': 3},
      ],
      'more': true,
    });
    expect(v.toSet(), {
      const SchemaViolation('/items/0/id', SchemaViolationKind.required),
      const SchemaViolation('/items/0/text', SchemaViolationKind.tooLong),
      const SchemaViolation('/items/0/label', SchemaViolationKind.notInEnum),
      const SchemaViolation('/items/0/confidence', SchemaViolationKind.aboveMaximum),
      const SchemaViolation('/items/0/count', SchemaViolationKind.belowMinimum),
      const SchemaViolation('/items/0/extra', SchemaViolationKind.additionalProperty),
      const SchemaViolation('/items/1/id', SchemaViolationKind.type),
      const SchemaViolation('/items/1/confidence', SchemaViolationKind.belowMinimum),
      const SchemaViolation('/items/1/count', SchemaViolationKind.type),
      const SchemaViolation('/items/1/note', SchemaViolationKind.type),
      const SchemaViolation('/more', SchemaViolationKind.additionalProperty),
    });
    expect(_cleanup.validate({'items': List.filled(4, {'id': 'a', 'text': 'b'})}),
        [const SchemaViolation('/items', SchemaViolationKind.tooLong)]);
    expect(_cleanup.validate(<Object?>[]), [const SchemaViolation('', SchemaViolationKind.type)]);
    expect(_cleanup.isValid({'items': <Object?>[]}), isTrue);
  });

  test('maxLength counts code points, not UTF-16 units', () {
    final s = JsonSchemaSpec(name: 's', schema: {'type': 'string', 'maxLength': 2});
    expect(s.isValid('😀😀'), isTrue);
    expect(s.isValid('😀😀😀'), isFalse);
  });

  test('violations never carry values', () {
    final v = _cleanup.validate({'items': [{'id': 'c1', 'text': 'private words here'}]});
    expect(v.single.toString(), isNot(contains('private')));
  });

  test('keywords outside the subset are refused when the schema is built', () {
    for (final bad in <Map<String, Object?>>[
      {'type': 'string', 'pattern': '^a'},
      {'type': 'object', 'additionalProperties': true},
      {'type': 'object', 'additionalProperties': {'type': 'string'}},
      {'type': 'string', 'format': 'email'},
      {'oneOf': []},
      {'\$ref': '#/x'},
      {'type': 'date'},
      {'type': 'string', 'maxLength': -1},
      {'type': 'array', 'items': {'type': 'string', 'minimum': 'a'}},
      {'enum': []},
    ]) {
      expect(() => JsonSchemaSpec(name: 'x', schema: bad), throwsArgumentError, reason: '$bad');
    }
    expect(() => JsonSchemaSpec(name: 'has space', schema: {'type': 'object'}), throwsArgumentError);
  });

  test('the stored schema is deeply unmodifiable', () {
    final props = (_cleanup.schema['properties'] as Map<String, Object?>);
    expect(() => props['x'] = 1, throwsUnsupportedError);
    expect(() => (_cleanup.schema['required'] as List<Object?>).add('y'), throwsUnsupportedError);
  });
}
