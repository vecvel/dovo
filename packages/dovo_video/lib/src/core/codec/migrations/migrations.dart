// OWNER: CORE-23
// EXTENDED: AIS-04 (the first production step, s1 → s2; AI_STUDIO_PLAN D-53)
//
// The project side of the migration framework (ARCH §8.5, D-12; the framework itself is
// dovo_data's `Migrations`): the `.dnproj` header stamp, the shipped project chain and the
// pre-migration backup name.
//
// The repository (CORE-25) copies the original document to `backups/pre-migration-s<N>.dnproj` on
// the first save after a migration ([Migrations.needsPreMigrationBackup], [preMigrationBackupNameOf])
// and reports `LoadedProject.migratedFrom` ([MigrationResult.migratedFrom]). Migrations run in the
// decode isolate, before `ProjectJsonCodec.decodeJson`.
//
// v1.1 shipped the framework with an empty production chain (schema 1 is the first shipped
// schema) plus the test-only [testMigrationS0ToS1] that exercises every part of it (see
// `test/core/codec_migrations/`). 1.2.0 adds the first production step, `s1 → s2` (cue markup → spans,
// `s1_to_s2.dart`); schema 2 is the only 1.2.0 schema (ARCH v1.2 V2-03).

import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:dovo_data/files.dart';

import '../schema_version.dart';
import 's1_to_s2.dart';

part 's0_to_s1.dart';

/// The two numbers of a header that decide [SchemaCompatibility].
@immutable
final class SchemaStamp {
  /// Creates a stamp.
  const SchemaStamp({required this.schema, required this.minReader});

  /// The body schema of the document.
  final int schema;

  /// The oldest reader schema that can read the document.
  final int minReader;

  /// The stamp of a parsed header.
  factory SchemaStamp.of(ProjectHeader header) => SchemaStamp(schema: header.schema, minReader: header.minReader);

  /// Reads the stamp from the first line of [document] (or of any prefix containing the first
  /// `\n`): **only the bytes before the first `\n` are decoded**, so a corrupt or huge body is
  /// never touched, and the header may carry fields this build does not know (a newer app may
  /// have added, renamed or dropped any key other than `format`, `schema` and `minReader`).
  /// Throws [DocumentFormatException] when there is no complete, well-formed header line.
  static SchemaStamp readFrom(Uint8List document) {
    final end = ProjectHeader.headerLineEnd(document);
    if (end < 0) throw const DocumentFormatException('no header line');
    final Object? raw;
    try {
      raw = jsonDecode(utf8.decode(Uint8List.sublistView(document, 0, end)));
    } on FormatException {
      throw const DocumentFormatException('header is not JSON');
    }
    if (raw is! Map || raw['format'] != projectFormatName) throw const DocumentFormatException('not a project document', 'format');
    final header = raw;
    int count(String key) {
      final v = header[key];
      if (v is int && v >= 0) return v;
      throw DocumentFormatException('expected a non-negative integer', key);
    }

    return SchemaStamp(schema: count('schema'), minReader: count('minReader'));
  }

  @override
  bool operator ==(Object other) => other is SchemaStamp && other.schema == schema && other.minReader == minReader;

  @override
  int get hashCode => Object.hash(schema, minReader);

  @override
  String toString() => 'SchemaStamp(schema $schema, minReader $minReader)';
}

/// The migrations this build ships for projects: `s1 → s2` ([migrationS1ToS2]). Schema 1 is the
/// first shipped schema, so every `schema < 1` document is [SchemaCompatibility.unsupportedOld].
final Migrations projectMigrations = Migrations(const [migrationS1ToS2], target: currentProjectSchema);

/// File name of the pre-migration backup of a schema [fromSchema] project document.
String preMigrationBackupNameOf(int fromSchema) => 'pre-migration-s$fromSchema.dnproj';

/// Project-document helpers on [Migrations].
extension ProjectMigrations on Migrations {
  /// [Migrations.classify] for a parsed header.
  SchemaCompatibility classifyHeader(ProjectHeader header) => classify(schema: header.schema, minReader: header.minReader);

  /// [Migrations.classify] for a document's bytes using only its first line (the body is never
  /// parsed). Throws [DocumentFormatException] when the header line is missing or malformed.
  SchemaCompatibility classifyDocument(Uint8List document) {
    final stamp = SchemaStamp.readFrom(document);
    return classify(schema: stamp.schema, minReader: stamp.minReader);
  }
}

/// Project-document helpers on [MigrationResult].
extension ProjectMigrationResult on MigrationResult {
  /// File name of the pre-migration backup, or null when nothing was migrated.
  String? get preMigrationBackupName => migrated ? preMigrationBackupNameOf(fromSchema) : null;
}
