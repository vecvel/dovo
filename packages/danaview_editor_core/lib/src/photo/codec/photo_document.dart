// OWNER: VED-02
//
// Whole `.dnphoto` documents (ARCH v1.2 §5.7): `{header}\n{body}\n`, classified from the header
// alone by the v1.1 D-12 rules through the CORE-23 migration framework with the photo format's own,
// empty chain ([photoMigrations]; schema 1 is the first photo schema):
//
// - `minReader` above this build → [PhotoFormatIssue.needsNewerApp] (refused, the body is never
//   parsed);
// - `schema` above this build, `minReader` at or below it → decoded best effort and returned with
//   [PhotoDocumentRead.readOnly] (saving would drop what this build does not understand);
// - `schema` below the oldest migratable → [PhotoFormatIssue.unsupportedOld];
// - otherwise migrated (nothing to run in 1.2.0) and decoded with repairs.
//
// Integrity: when the header records `bodyBytes`/`bodySha256` the body must match them (torn or
// truncated writes are rejected so the atomic-file fallback picks the `.bak` or a complete tmp).

import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../../codec/migrations/migrations.dart' show Migrations, SchemaCompatibility;
import '../model/photo_ids.dart';
import '../model/photo_recipe.dart';
import 'photo_header.dart';
import 'photo_json_codec.dart';

/// The photo format's migrations: an empty chain to [currentPhotoSchema] (CORE-23 framework).
final Migrations photoMigrations = Migrations(const [], target: currentPhotoSchema);

/// A decoded document.
@immutable
final class PhotoDocumentRead {
  /// Creates a read result.
  PhotoDocumentRead({required this.recipe, required this.header, required this.compatibility, List<PhotoDecodeWarning> warnings = const [], this.migratedFrom})
      : warnings = List.unmodifiable(warnings);

  /// The recipe.
  final PhotoRecipe recipe;

  /// The header line.
  final PhotoHeader header;

  /// What this build may do with the document (`current` or `readOnlyNewer`; the blocked cases
  /// throw).
  final SchemaCompatibility compatibility;

  /// Repairs made while decoding.
  final List<PhotoDecodeWarning> warnings;

  /// The schema the body was migrated from, or null.
  final int? migratedFrom;

  /// Whether the document must not be saved by this build (written by a newer schema).
  bool get readOnly => compatibility == SchemaCompatibility.readOnlyNewer;
}

/// Pure functions over `.dnphoto` bytes.
abstract final class PhotoDocument {
  static const PhotoRecipeCodec _codec = PhotoRecipeCodec();

  /// The document bytes of [recipe]: header (with length and checksum) + body, each ending in `\n`.
  static Uint8List encode(PhotoRecipe recipe, {String? app, DateTime? savedAt}) {
    final body = _codec.encodeBytes(recipe);
    final header = utf8.encode(PhotoHeader.forBody(body, app: app, savedAt: savedAt).encodeLine());
    final out = Uint8List(header.length + body.length + 2);
    out.setRange(0, header.length, header);
    out[header.length] = 0x0A;
    out.setRange(header.length + 1, header.length + 1 + body.length, body);
    out[out.length - 1] = 0x0A;
    return out;
  }

  /// The header only (the body is not touched). Throws [PhotoFormatException].
  static PhotoHeader readHeader(Uint8List document) => PhotoHeader.readFrom(document);

  /// What this build may do with [document], from its header alone. Throws
  /// [PhotoFormatException] when the header is missing or malformed.
  static SchemaCompatibility classify(Uint8List document) {
    final h = PhotoHeader.readFrom(document);
    return photoMigrations.classify(schema: h.schema, minReader: h.minReader);
  }

  /// The header and the verified body line. Throws [PhotoFormatException] (`noHeader`,
  /// `badHeader`, `truncated`, `checksumMismatch`, `trailingData`).
  static ({PhotoHeader header, Uint8List body}) split(Uint8List document) {
    final header = PhotoHeader.readFrom(document);
    final start = PhotoHeader.headerLineEnd(document) + 1;
    final Uint8List body;
    final expected = header.bodyBytes;
    if (expected != null) {
      if (document.length - start < expected) throw const PhotoFormatException(PhotoFormatIssue.truncated);
      final end = start + expected;
      final rest = document.length - end;
      if (rest > 1 || (rest == 1 && document[end] != 0x0A)) throw const PhotoFormatException(PhotoFormatIssue.trailingData);
      body = Uint8List.sublistView(document, start, end);
    } else {
      var end = document.length;
      if (end > start && document[end - 1] == 0x0A) end--;
      body = Uint8List.sublistView(document, start, end);
      if (body.contains(0x0A)) throw const PhotoFormatException(PhotoFormatIssue.trailingData);
    }
    if (!header.matchesBody(body)) throw const PhotoFormatException(PhotoFormatIssue.checksumMismatch);
    return (header: header, body: body);
  }

  /// Whether [document] is complete and intact: a photo header, and a body that matches its
  /// recorded length and checksum (or, when none is recorded, parses as a JSON object). The
  /// validity test for the atomic-file fallback.
  static bool isIntact(Uint8List document) {
    try {
      final parts = split(document);
      if (parts.header.bodySha256 != null) return true;
      return jsonDecode(utf8.decode(parts.body)) is Map;
    } on PhotoFormatException {
      return false;
    } on FormatException {
      return false;
    }
  }

  /// Decodes [document] (see the file header). [fallbackId] replaces a missing or malformed body
  /// id (the store passes the recipe's directory id). Throws [PhotoFormatException].
  static PhotoDocumentRead decode(Uint8List document, {PhotoId? fallbackId}) {
    final header = PhotoHeader.readFrom(document);
    final compatibility = photoMigrations.classify(schema: header.schema, minReader: header.minReader);
    switch (compatibility) {
      case SchemaCompatibility.needsNewerApp:
        throw PhotoFormatException(PhotoFormatIssue.needsNewerApp, 'minReader ${header.minReader}');
      case SchemaCompatibility.unsupportedOld:
        throw PhotoFormatException(PhotoFormatIssue.unsupportedOld, 'schema ${header.schema}');
      case SchemaCompatibility.current || SchemaCompatibility.needsMigration || SchemaCompatibility.readOnlyNewer:
        break;
    }
    final parts = split(document);
    final String text;
    try {
      text = utf8.decode(parts.body);
    } on FormatException {
      throw const PhotoFormatException(PhotoFormatIssue.badBody, 'body is not UTF-8');
    }
    final Object? raw;
    try {
      raw = jsonDecode(text);
    } on FormatException {
      throw const PhotoFormatException(PhotoFormatIssue.badBody, 'body is not JSON');
    }
    if (raw is! Map<String, Object?>) throw const PhotoFormatException(PhotoFormatIssue.badBody, 'body is not an object');
    var body = raw;
    int? migratedFrom;
    if (compatibility == SchemaCompatibility.needsMigration) {
      final m = photoMigrations.migrate(body, from: header.schema);
      body = m.body;
      migratedFrom = m.migratedFrom;
    }
    final decoded = _codec.decodeJson(body, fallbackId: fallbackId);
    return PhotoDocumentRead(
      recipe: decoded.recipe,
      header: header,
      compatibility: compatibility,
      warnings: decoded.warnings,
      migratedFrom: migratedFrom,
    );
  }
}
