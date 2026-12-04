// OWNER: VED-02
//
// JSON values kept verbatim by the `.dvphoto` model (ARCH v1.2 §5.7): the unknown keys of every
// object (kept on round trip), the overlay specs (typed by VED-11) and the beauty slot (typed by
// VED-15). They are deep, unmodifiable copies so a recipe stays immutable, and compare by value.

import 'package:collection/collection.dart';

/// A JSON object as decoded by `dart:convert` (string keys; values are null, bool, num, String,
/// lists and objects).
typedef PhotoJson = Map<String, Object?>;

/// The empty, unmodifiable [PhotoJson].
const PhotoJson emptyPhotoJson = <String, Object?>{};

/// Value equality of JSON trees (maps compare without regard to key order).
const DeepCollectionEquality photoJsonEquality = DeepCollectionEquality();

/// A deep, unmodifiable copy of [json] (returns [emptyPhotoJson] for an empty map).
PhotoJson frozenPhotoJson(Map<String, Object?> json) {
  if (json.isEmpty) return emptyPhotoJson;
  return Map<String, Object?>.unmodifiable({for (final e in json.entries) e.key: frozenPhotoJsonValue(e.value)});
}

/// A deep, unmodifiable copy of one JSON value (maps and lists are copied; scalars returned as is).
Object? frozenPhotoJsonValue(Object? value) => switch (value) {
      Map() => Map<String, Object?>.unmodifiable({for (final e in value.entries) '${e.key}': frozenPhotoJsonValue(e.value)}),
      List() => List<Object?>.unmodifiable([for (final e in value) frozenPhotoJsonValue(e)]),
      _ => value,
    };

/// A hash of a JSON tree consistent with [photoJsonEquality].
int photoJsonHash(Object? json) => photoJsonEquality.hash(json);
