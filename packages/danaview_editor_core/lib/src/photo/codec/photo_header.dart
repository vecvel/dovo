// OWNER: VED-02
//
// The `.dnphoto` header line (ARCH v1.2 §5.7): like `.dnproj` (v1.1 ARCH §8.2) a document is two
// UTF-8 lines, this header then the body. The header always carries `format`, `schema` and
// `minReader` (the D-12 pair that decides, from the header alone, whether this build may read or
// save the document); this build also writes `app`, `savedAt`, `bodyBytes` and `bodySha256` so torn
// and truncated writes are detected and the atomic-file fallback picks an intact copy. A header with
// only the first three keys (the ARCH §5.7 sample) is valid; unknown header keys are ignored.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

/// The `format` value of every photo recipe header.
const String photoFormatName = 'danaview.photo';

/// The body schema this build writes and reads natively (`schema/photo.v1.schema.json`).
const int currentPhotoSchema = 1;

/// The oldest reader schema that can read what this build writes (D-12).
const int currentPhotoMinReader = 1;

/// Why bytes are not a usable `.dnphoto` document.
enum PhotoFormatIssue {
  /// No complete header line.
  noHeader,

  /// The first line is not a photo recipe header.
  badHeader,

  /// Fewer body bytes than the header records.
  truncated,

  /// The body has the wrong SHA-256 (bit flip, torn write).
  checksumMismatch,

  /// More than one body line.
  trailingData,

  /// The body is not a JSON object, or lacks the parts no repair can invent (id, source).
  badBody,

  /// Written by a newer app whose `minReader` is above this build (D-12): blocked.
  needsNewerApp,

  /// Written by an older schema this build has no migration for.
  unsupportedOld,
}

/// Bytes that are not a usable `.dnphoto` document. [message] never holds paths or user text.
@immutable
final class PhotoFormatException implements Exception {
  /// Creates the exception.
  const PhotoFormatException(this.issue, [this.message = '']);

  /// What is wrong.
  final PhotoFormatIssue issue;

  /// Diagnostic detail.
  final String message;

  @override
  String toString() => 'PhotoFormatException(${issue.name}${message.isEmpty ? '' : ': $message'})';
}

/// The first line of a `.dnphoto` document.
@immutable
final class PhotoHeader {
  /// Creates a header.
  const PhotoHeader({
    this.schema = currentPhotoSchema,
    this.minReader = currentPhotoMinReader,
    this.app,
    this.savedAt,
    this.bodyBytes,
    this.bodySha256,
  });

  /// A header for [body] (the exact body-line bytes) with its length and checksum.
  factory PhotoHeader.forBody(Uint8List body, {String? app, DateTime? savedAt, int schema = currentPhotoSchema, int minReader = currentPhotoMinReader}) =>
      PhotoHeader(
        schema: schema,
        minReader: minReader,
        app: app,
        savedAt: savedAt?.toUtc(),
        bodyBytes: body.length,
        bodySha256: sha256.convert(body).toString(),
      );

  /// The longest header line accepted.
  static const int maxHeaderBytes = 4096;

  /// Body schema of the document.
  final int schema;

  /// Oldest reader schema that can read the document.
  final int minReader;

  /// App version that wrote it, or null.
  final String? app;

  /// When it was written (UTC), or null.
  final DateTime? savedAt;

  /// Exact UTF-8 length of the body line, or null when not recorded.
  final int? bodyBytes;

  /// Lower-case hex SHA-256 of the body line, or null when not recorded.
  final String? bodySha256;

  /// Whether [body] matches the recorded length and checksum (true when none is recorded).
  bool matchesBody(Uint8List body) {
    if (bodyBytes != null && body.length != bodyBytes) return false;
    if (bodySha256 != null && sha256.convert(body).toString() != bodySha256) return false;
    return true;
  }

  /// JSON object in the fixed key order (absent fields omitted).
  Map<String, Object?> toJson() => {
        'format': photoFormatName,
        'schema': schema,
        'minReader': minReader,
        if (app != null) 'app': app,
        if (savedAt != null) 'savedAt': savedAt!.toUtc().toIso8601String(),
        if (bodyBytes != null) 'bodyBytes': bodyBytes,
        if (bodySha256 != null) 'bodySha256': bodySha256,
      };

  /// The header line without its trailing `\n`.
  String encodeLine() => jsonEncode(toJson());

  /// Parses a decoded header object. Throws [PhotoFormatException] (`badHeader`).
  static PhotoHeader fromJson(Map<String, Object?> j) {
    if (j['format'] != photoFormatName) throw const PhotoFormatException(PhotoFormatIssue.badHeader, 'not a photo recipe');
    int count(String key) {
      final v = j[key];
      if (v is int && v >= 0) return v;
      throw PhotoFormatException(PhotoFormatIssue.badHeader, 'expected a non-negative integer: $key');
    }

    final app = j['app'];
    final savedAtRaw = j['savedAt'];
    final savedAt = savedAtRaw is String ? DateTime.tryParse(savedAtRaw)?.toUtc() : null;
    final sha = j['bodySha256'];
    if (sha != null && (sha is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha))) {
      throw const PhotoFormatException(PhotoFormatIssue.badHeader, 'expected 64 hex digits: bodySha256');
    }
    return PhotoHeader(
      schema: count('schema'),
      minReader: count('minReader'),
      app: app is String ? app : null,
      savedAt: savedAt,
      bodyBytes: j.containsKey('bodyBytes') && j['bodyBytes'] != null ? count('bodyBytes') : null,
      bodySha256: sha as String?,
    );
  }

  /// Reads the header of [document] (or of any prefix that contains the first `\n`) without
  /// touching the body. Throws [PhotoFormatException] (`noHeader`, `badHeader`).
  static PhotoHeader readFrom(Uint8List document) {
    final end = headerLineEnd(document);
    if (end < 0 || end > maxHeaderBytes) throw const PhotoFormatException(PhotoFormatIssue.noHeader, 'no header line');
    final Object? raw;
    try {
      raw = jsonDecode(utf8.decode(Uint8List.sublistView(document, 0, end)));
    } on FormatException {
      throw const PhotoFormatException(PhotoFormatIssue.badHeader, 'header is not JSON');
    }
    if (raw is! Map<String, Object?>) throw const PhotoFormatException(PhotoFormatIssue.badHeader, 'header is not an object');
    return fromJson(raw);
  }

  /// Index of the `\n` ending the header line, or -1.
  static int headerLineEnd(Uint8List document) => document.indexOf(0x0A);

  @override
  bool operator ==(Object other) =>
      other is PhotoHeader &&
      other.schema == schema &&
      other.minReader == minReader &&
      other.app == app &&
      other.savedAt == savedAt &&
      other.bodyBytes == bodyBytes &&
      other.bodySha256 == bodySha256;

  @override
  int get hashCode => Object.hash(schema, minReader, app, savedAt, bodyBytes, bodySha256);

  @override
  String toString() => 'PhotoHeader(schema $schema, minReader $minReader${bodyBytes == null ? '' : ', $bodyBytes bytes'})';
}
