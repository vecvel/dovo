// OWNER: AIS-08
//
// A small JSON Schema validator for contract responses (AI_STUDIO_PLAN D-51 step 2). It supports
// exactly the subset the contracts use and all five providers accept: `type` (object, array, string,
// number, integer, boolean, null, or a list of them), `properties`, `required`,
// `additionalProperties: false`, `items`, `minItems`/`maxItems`, `enum`, `minLength`/`maxLength`,
// `minimum`/`maximum` and `description`. A schema using any other keyword is rejected when the
// spec is built, so a contract can never rely on a check this validator does not make.

import 'dart:collection';

/// The JSON Schema keywords [JsonSchemaSpec] accepts.
const Set<String> jsonSchemaLiteKeywords = {
  'type',
  'properties',
  'required',
  'additionalProperties',
  'items',
  'minItems',
  'maxItems',
  'enum',
  'minLength',
  'maxLength',
  'minimum',
  'maximum',
  'description',
};

const Set<String> _types = {'object', 'array', 'string', 'number', 'integer', 'boolean', 'null'};

/// What a [SchemaViolation] is about.
enum SchemaViolationKind {
  /// The value has the wrong type.
  type,

  /// A required property is missing.
  required,

  /// A property not in `properties` while `additionalProperties` is false.
  additionalProperty,

  /// A string or array is shorter than allowed.
  tooShort,

  /// A string or array is longer than allowed.
  tooLong,

  /// A value not in `enum`.
  notInEnum,

  /// A number below `minimum`.
  belowMinimum,

  /// A number above `maximum`.
  aboveMaximum,
}

/// One failed check, at a JSON Pointer [path]. Never carries the value (rule 30).
final class SchemaViolation {
  /// Creates a violation.
  const SchemaViolation(this.path, this.kind);

  /// JSON Pointer of the failing value (`''` for the root, `/items/3/text`).
  final String path;

  /// What failed.
  final SchemaViolationKind kind;

  @override
  bool operator ==(Object other) => other is SchemaViolation && other.path == path && other.kind == kind;

  @override
  int get hashCode => Object.hash(path, kind);

  @override
  String toString() => '${kind.name} at "$path"';
}

/// A named output schema of a contract (D-51), restricted to [jsonSchemaLiteKeywords].
final class JsonSchemaSpec {
  /// Creates a spec. Throws [ArgumentError] when [schema] uses a keyword outside the subset, an
  /// unknown type, `additionalProperties` other than false, or a malformed keyword value.
  JsonSchemaSpec({required this.name, required Map<String, Object?> schema})
      : schema = _freeze(schema) as Map<String, Object?> {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(name)) throw ArgumentError.value(name, 'name', 'needs 1-64 of [A-Za-z0-9_-]');
    _check(this.schema, '');
  }

  /// The schema name providers need (e.g. OpenAI `json_schema.name`).
  final String name;

  /// The schema as JSON (deeply unmodifiable).
  final Map<String, Object?> schema;

  /// Every violation of [value]; empty when it is valid.
  List<SchemaViolation> validate(Object? value) {
    final out = <SchemaViolation>[];
    _validate(schema, value, '', out);
    return out;
  }

  /// Whether [value] is valid.
  bool isValid(Object? value) => validate(value).isEmpty;

  @override
  String toString() => 'JsonSchemaSpec($name)';

  static Object? _freeze(Object? v) => switch (v) {
        Map<Object?, Object?>() => UnmodifiableMapView({for (final e in v.entries) e.key as String: _freeze(e.value)}),
        List<Object?>() => List<Object?>.unmodifiable(v.map(_freeze)),
        _ => v,
      };

  static void _check(Map<String, Object?> s, String at) {
    for (final key in s.keys) {
      if (!jsonSchemaLiteKeywords.contains(key)) throw ArgumentError('Unsupported schema keyword `$key` at "$at".');
    }
    final type = s['type'];
    final types = switch (type) {
      String() => [type],
      List<Object?>() when type.isNotEmpty && type.every((t) => t is String) => type.cast<String>(),
      null => const <String>[],
      _ => throw ArgumentError('Bad `type` at "$at".'),
    };
    for (final t in types) {
      if (!_types.contains(t)) throw ArgumentError('Unknown type `$t` at "$at".');
    }
    final props = s['properties'];
    if (props != null) {
      if (props is! Map<String, Object?>) throw ArgumentError('Bad `properties` at "$at".');
      for (final e in props.entries) {
        final sub = e.value;
        if (sub is! Map<String, Object?>) throw ArgumentError('Bad property schema at "$at/${e.key}".');
        _check(sub, '$at/properties/${e.key}');
      }
    }
    final required = s['required'];
    if (required != null && (required is! List<Object?> || required.any((r) => r is! String))) {
      throw ArgumentError('Bad `required` at "$at".');
    }
    if (s.containsKey('additionalProperties') && s['additionalProperties'] != false) {
      throw ArgumentError('`additionalProperties` may only be false at "$at".');
    }
    final items = s['items'];
    if (items != null) {
      if (items is! Map<String, Object?>) throw ArgumentError('Bad `items` at "$at".');
      _check(items, '$at/items');
    }
    for (final k in ['minItems', 'maxItems', 'minLength', 'maxLength']) {
      final v = s[k];
      if (v != null && (v is! int || v < 0)) throw ArgumentError('Bad `$k` at "$at".');
    }
    for (final k in ['minimum', 'maximum']) {
      if (s[k] != null && s[k] is! num) throw ArgumentError('Bad `$k` at "$at".');
    }
    final en = s['enum'];
    if (en != null && (en is! List<Object?> || en.isEmpty)) throw ArgumentError('Bad `enum` at "$at".');
    if (s['description'] != null && s['description'] is! String) throw ArgumentError('Bad `description` at "$at".');
  }

  static bool _hasType(Object? v, String t) => switch (t) {
        'object' => v is Map,
        'array' => v is List,
        'string' => v is String,
        'number' => v is num,
        'integer' => v is int || (v is double && v == v.truncateToDouble() && v.isFinite),
        'boolean' => v is bool,
        'null' => v == null,
        _ => false,
      };

  static String _escape(String key) => key.replaceAll('~', '~0').replaceAll('/', '~1');

  static void _validate(Map<String, Object?> s, Object? v, String at, List<SchemaViolation> out) {
    final type = s['type'];
    if (type != null) {
      final types = type is String ? [type] : (type as List<Object?>).cast<String>();
      if (!types.any((t) => _hasType(v, t))) {
        out.add(SchemaViolation(at, SchemaViolationKind.type));
        return;
      }
    }
    final en = s['enum'];
    if (en is List<Object?> && !en.contains(v)) out.add(SchemaViolation(at, SchemaViolationKind.notInEnum));
    if (v is Map) {
      final props = (s['properties'] as Map<String, Object?>?) ?? const {};
      for (final r in (s['required'] as List<Object?>?) ?? const []) {
        if (!v.containsKey(r)) out.add(SchemaViolation('$at/${_escape(r as String)}', SchemaViolationKind.required));
      }
      for (final e in v.entries) {
        final key = e.key is String ? e.key as String : '${e.key}';
        final sub = props[key];
        if (sub is Map<String, Object?>) {
          _validate(sub, e.value, '$at/${_escape(key)}', out);
        } else if (s['additionalProperties'] == false) {
          out.add(SchemaViolation('$at/${_escape(key)}', SchemaViolationKind.additionalProperty));
        }
      }
    } else if (v is List) {
      final min = s['minItems'] as int?;
      final max = s['maxItems'] as int?;
      if (min != null && v.length < min) out.add(SchemaViolation(at, SchemaViolationKind.tooShort));
      if (max != null && v.length > max) out.add(SchemaViolation(at, SchemaViolationKind.tooLong));
      final items = s['items'];
      if (items is Map<String, Object?>) {
        for (var i = 0; i < v.length; i++) {
          _validate(items, v[i], '$at/$i', out);
        }
      }
    } else if (v is String) {
      final n = v.runes.length;
      final min = s['minLength'] as int?;
      final max = s['maxLength'] as int?;
      if (min != null && n < min) out.add(SchemaViolation(at, SchemaViolationKind.tooShort));
      if (max != null && n > max) out.add(SchemaViolation(at, SchemaViolationKind.tooLong));
    } else if (v is num) {
      final min = s['minimum'] as num?;
      final max = s['maximum'] as num?;
      if (min != null && v < min) out.add(SchemaViolation(at, SchemaViolationKind.belowMinimum));
      if (max != null && v > max) out.add(SchemaViolation(at, SchemaViolationKind.aboveMaximum));
    }
  }
}
