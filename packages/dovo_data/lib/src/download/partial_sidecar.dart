// The `.part.json` sidecar next to a partial download, and the atomic text write it (and the model
// manifests) use. Parsing is defensive: anything malformed reads as "absent", never as an
// exception, so a damaged file costs a re-download at worst.

library;

import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

/// The `.part.json` sidecar: `{url, bytes, sha256, written, updatedAt, catalogRevision}`.
@immutable
final class PartialSidecar {
  /// Creates a sidecar.
  const PartialSidecar({
    required this.url,
    required this.bytes,
    required this.sha256,
    required this.written,
    required this.updatedAt,
    required this.catalogRevision,
  });

  /// The catalog URL the partial belongs to (a signed CDN URL is never stored).
  final String url;

  /// Expected final size.
  final int bytes;

  /// Expected SHA-256.
  final String sha256;

  /// Bytes written when the sidecar was last updated (the part file may hold more).
  final int written;

  /// Last update (UTC).
  final DateTime updatedAt;

  /// Catalog revision the download started under.
  final int catalogRevision;

  /// JSON text.
  String encode() => jsonEncode({
        'url': url,
        'bytes': bytes,
        'sha256': sha256,
        'written': written,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'catalogRevision': catalogRevision,
      });

  /// Parses [text]; null when malformed.
  static PartialSidecar? tryDecode(String text) {
    try {
      final raw = jsonDecode(text);
      if (raw is! Map) return null;
      final url = raw['url'];
      final bytes = raw['bytes'];
      final sha = raw['sha256'];
      final written = raw['written'];
      final updatedAt = _date(raw['updatedAt']);
      final rev = raw['catalogRevision'];
      if (url is! String || bytes is! int || sha is! String || written is! int || written < 0 || updatedAt == null || rev is! int) {
        return null;
      }
      return PartialSidecar(url: url, bytes: bytes, sha256: sha.toLowerCase(), written: written, updatedAt: updatedAt, catalogRevision: rev);
    } on FormatException {
      return null;
    }
  }

  /// Reads the sidecar at [path]; null when missing or malformed.
  static Future<PartialSidecar?> read(String path) async {
    try {
      return tryDecode(await File(path).readAsString());
    } on FileSystemException {
      return null;
    }
  }
}

/// Writes [text] to [path] through a temp file and an atomic rename.
Future<void> writeStringAtomic(String path, String text) async {
  final tmp = File('$path.tmp');
  await tmp.writeAsString(text, flush: true);
  await tmp.rename(path);
}

DateTime? _date(Object? raw) => raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
