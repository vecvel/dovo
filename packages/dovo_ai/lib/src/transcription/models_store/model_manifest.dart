// OWNER: AI-09
//
// On-disk record of the model store (ai.md §5.2): the atomic `manifest.json` (written with dovo_data's
// `writeStringAtomic`; the `.part.json` sidecar is dovo_data's `PartialSidecar`). Parsing is defensive: anything malformed reads as "absent",
// never as an exception, so a damaged file costs a re-download at worst.

library;

import 'dart:convert';

import 'package:meta/meta.dart';

/// One installed file in `manifest.json`.
@immutable
final class ManifestEntry {
  /// Creates an entry.
  const ManifestEntry({
    required this.id,
    required this.file,
    required this.sha256,
    required this.bytes,
    required this.installedAt,
    required this.verifiedAt,
    this.lastUsedAt,
  });

  /// Catalog id.
  final String id;

  /// File name inside the models folder.
  final String file;

  /// SHA-256 the file was verified against.
  final String sha256;

  /// Size in bytes.
  final int bytes;

  /// Install time (UTC).
  final DateTime installedAt;

  /// When the hash was last verified (UTC).
  final DateTime verifiedAt;

  /// Last use (UTC).
  final DateTime? lastUsedAt;

  /// A copy with [lastUsedAt] replaced.
  ManifestEntry usedAt(DateTime at) =>
      ManifestEntry(id: id, file: file, sha256: sha256, bytes: bytes, installedAt: installedAt, verifiedAt: verifiedAt, lastUsedAt: at);

  /// JSON form.
  Map<String, Object?> toJson() => {
        'id': id,
        'file': file,
        'sha256': sha256,
        'bytes': bytes,
        'installedAt': installedAt.toUtc().toIso8601String(),
        'verifiedAt': verifiedAt.toUtc().toIso8601String(),
        if (lastUsedAt != null) 'lastUsedAt': lastUsedAt!.toUtc().toIso8601String(),
      };

  /// Parses one entry; null when malformed.
  static ManifestEntry? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final file = raw['file'];
    final sha = raw['sha256'];
    final bytes = raw['bytes'];
    final installedAt = _date(raw['installedAt']);
    final verifiedAt = _date(raw['verifiedAt']);
    if (id is! String || file is! String || sha is! String || bytes is! int || bytes <= 0) return null;
    if (installedAt == null || verifiedAt == null) return null;
    // A file name never leaves the models folder.
    if (file.isEmpty || file.contains('/') || file.contains(r'\') || file == '..' || file == '.') return null;
    return ManifestEntry(
      id: id,
      file: file,
      sha256: sha.toLowerCase(),
      bytes: bytes,
      installedAt: installedAt,
      verifiedAt: verifiedAt,
      lastUsedAt: _date(raw['lastUsedAt']),
    );
  }
}

/// `manifest.json`: `{schema: 1, installed: [...]}`.
@immutable
final class SpeechModelManifest {
  /// Creates a manifest.
  const SpeechModelManifest(this.installed);

  /// The manifest of a store with nothing installed.
  static const SpeechModelManifest empty = SpeechModelManifest([]);

  /// Schema version written and understood.
  static const int schema = 1;

  /// Installed files.
  final List<ManifestEntry> installed;

  /// The entry of [id], or null.
  ManifestEntry? entryOf(String id) {
    for (final e in installed) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// A copy with [entry] added or replaced.
  SpeechModelManifest upsert(ManifestEntry entry) =>
      SpeechModelManifest([for (final e in installed) if (e.id != entry.id) e, entry]);

  /// A copy without [id].
  SpeechModelManifest without(String id) => SpeechModelManifest([for (final e in installed) if (e.id != id) e]);

  /// JSON text.
  String encode() => const JsonEncoder.withIndent('  ').convert({
        'schema': schema,
        'installed': [for (final e in installed) e.toJson()],
      });

  /// Parses [text]; null when it is not a schema-1 manifest.
  static SpeechModelManifest? tryDecode(String text) {
    try {
      final raw = jsonDecode(text);
      if (raw is! Map || raw['schema'] != schema) return null;
      final list = raw['installed'];
      if (list is! List) return null;
      final entries = <ManifestEntry>[];
      for (final item in list) {
        final e = ManifestEntry.tryParse(item);
        if (e != null && !entries.any((x) => x.id == e.id)) entries.add(e);
      }
      return SpeechModelManifest(entries);
    } on FormatException {
      return null;
    }
  }
}

DateTime? _date(Object? raw) => raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
