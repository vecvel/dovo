// OWNER: AIS-23
//
// The app-level library of imported fonts (AI_STUDIO_PLAN D-61):
// `<support>/danaview/editor/fonts/<sha256>.<ttf|otf>` plus `fonts/index.json`, shared by every
// project. Keep the name `FontLibraryStore`: the editor's root provider `fontLibraryProvider`
// (AIS-01) is typed with it and EditorBootstrap (AIS-37) overrides it with [FileFontLibraryStore].
//
// * **Import** from a picked temporary file (AIS-24 copies picks into `work/picks/`): extension
//   `.ttf`/`.otf`, at most 30 MB, `inspectSfnt` (D-61), SHA-256 of the bytes that were inspected,
//   dedupe by hash (importing the same file again returns the stored font), at most 200 fonts, the
//   caller's `canLoad` check (`ui.loadFontFromList`, AIS-25), then the bytes are written to a
//   `.part-<rand>` sibling, renamed to `<sha256>.<ext>` and the index is rewritten atomically
//   (`AtomicFile` over `StoreFs`). The picked file is only read, never moved or deleted.
// * Projects reference fonts by id `usr_<sha256[0:16]>` ([importedFontIdOf]); `refs.json` lists
//   them (`importedFontIdsOf`, file_project_repository.dart), so [FontLibraryStore.usage] counts
//   projects without opening documents.
// * **Rename** changes only the display name. **Delete** rewrites the index first, then deletes the
//   file through `OwnedFileDeleter` (the only delete path). Fonts are never garbage-collected.
// * **Crash safety**: every step leaves a valid index (main, tmp or bak, `AtomicFile`). On the
//   first load after a crash, `.part-*` leftovers and font files the (valid) index does not list
//   are removed (an import or delete that did not finish); when no valid index exists at all, the
//   index is rebuilt from the font files (each re-inspected and checked against its name).
// * Index (`schema` 1): `{"format":"danaview.editor.fontLibrary","schema":1,"fonts":[{"id","sha256",
//   "name","bytes","imported","info":{…SfntInfo…}}]}`. No path is ever stored. An index written by
//   a newer schema is read best effort and never written (writes fail with `newerSchema`).
//
// Privacy (rule 30): nothing here logs; failures carry codes only, never names or paths.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../formats/sfnt_inspector.dart';
import 'atomic_file.dart';
import 'file_project_repository.dart' show decodeProjectRefsFonts;
import 'owned_file_deleter.dart';
import 'store_fs.dart';
import 'store_roots.dart';

/// Prefix of imported-font ids.
const String importedFontIdPrefix = 'usr_';

final RegExp _fontIdPattern = RegExp(r'^usr_[0-9a-f]{16}$');
final RegExp _shaPattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp _fontFilePattern = RegExp(r'^([0-9a-f]{64})\.(ttf|otf)$');

/// Whether [id] is an imported-font id (`usr_` + 16 lowercase hex digits).
bool isImportedFontId(String id) => _fontIdPattern.hasMatch(id);

/// The id of the font whose SHA-256 (64 lowercase hex digits) is [sha256Hex].
String importedFontIdOf(String sha256Hex) => '$importedFontIdPrefix${sha256Hex.substring(0, 16)}';

/// Most fonts in the library (D-61).
const int maxLibraryFonts = 200;

/// Most characters (graphemes) of a display name.
const int maxFontDisplayNameLength = 60;

/// The display name trimmed with control characters removed and whitespace collapsed; null when
/// empty or longer than [maxFontDisplayNameLength] graphemes.
String? normalizeFontDisplayName(String raw) {
  final cleaned = raw
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F-\u009F  ]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (cleaned.isEmpty || cleaned.characters.length > maxFontDisplayNameLength) return null;
  return cleaned;
}

/// The display name given to a newly imported font: the family, plus the style unless it is
/// "Regular", cut to [maxFontDisplayNameLength] graphemes.
String defaultFontDisplayName(SfntInfo info) {
  final style = info.style.trim();
  final name = style.isEmpty || style.toLowerCase() == 'regular' ? info.family : '${info.family} $style';
  final chars = name.characters;
  return chars.length <= maxFontDisplayNameLength ? name : chars.take(maxFontDisplayNameLength).toString().trim();
}

/// One font of the library.
@immutable
final class LibraryFont {
  /// Creates an entry.
  const LibraryFont({
    required this.sha256,
    required this.info,
    required this.displayName,
    required this.sizeBytes,
    required this.importedAt,
  });

  /// SHA-256 of the file (64 lowercase hex digits).
  final String sha256;

  /// What the inspector learned (family, style, scripts, fsType, …).
  final SfntInfo info;

  /// The name shown in the font picker and Settings (user-editable).
  final String displayName;

  /// File size in bytes.
  final int sizeBytes;

  /// When it was imported (UTC).
  final DateTime importedAt;

  /// The id projects reference: `usr_<sha256[0:16]>`.
  String get id => importedFontIdOf(sha256);

  /// The file name inside the library directory: `<sha256>.<ttf|otf>`.
  String get fileName => '$sha256.${info.fileExtension}';

  /// A copy with another display name.
  LibraryFont withDisplayName(String name) =>
      LibraryFont(sha256: sha256, info: info, displayName: name, sizeBytes: sizeBytes, importedAt: importedAt);

  /// Index entry JSON.
  Map<String, Object?> toJson() => {
        'id': id,
        'sha256': sha256,
        'name': displayName,
        'bytes': sizeBytes,
        'imported': importedAt.toUtc().toIso8601String(),
        'info': info.toJson(),
      };

  /// Parses an index entry; null when malformed.
  static LibraryFont? tryFromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final id = json['id'], sha = json['sha256'], name = json['name'], size = json['bytes'], imported = json['imported'];
    if (sha is! String || !_shaPattern.hasMatch(sha) || id != importedFontIdOf(sha)) return null;
    if (name is! String || size is! int || size <= 0 || size > maxFontFileBytes || imported is! String) return null;
    final display = normalizeFontDisplayName(name);
    final at = DateTime.tryParse(imported);
    final info = SfntInfo.tryFromJson(json['info']);
    if (display == null || at == null || info == null) return null;
    return LibraryFont(sha256: sha, info: info, displayName: display, sizeBytes: size, importedAt: at.toUtc());
  }

  @override
  bool operator ==(Object other) =>
      other is LibraryFont &&
      other.sha256 == sha256 &&
      other.info == info &&
      other.displayName == displayName &&
      other.sizeBytes == sizeBytes &&
      other.importedAt == importedAt;

  @override
  int get hashCode => Object.hash(sha256, info, displayName, sizeBytes, importedAt);
}

/// Why an import was refused (each maps to U16 copy).
enum FontImportFailure {
  /// Not a `.ttf`/`.otf` file, or a collection or web font ("isn't a font Danaview can use").
  unsupportedType,

  /// Larger than 30 MB ("Font files up to 30 MB are supported.").
  tooLarge,

  /// The inspector rejected it ([FontImportRejected.sfnt] says why).
  invalidFont,

  /// The caller's load check failed ("This font couldn't be loaded.").
  loadFailed,

  /// The library already holds [maxLibraryFonts] fonts.
  libraryFull,
}

/// A font file that passed inspection but is not (necessarily) in the library yet.
@immutable
final class FontCandidate {
  /// Creates a candidate.
  const FontCandidate({required this.sha256, required this.info, required this.sizeBytes});

  /// SHA-256 of the inspected bytes.
  final String sha256;

  /// Inspector result.
  final SfntInfo info;

  /// File size in bytes.
  final int sizeBytes;

  /// The id it gets (or has) in the library.
  String get id => importedFontIdOf(sha256);
}

/// The result of [FontLibraryStore.inspectFile].
@immutable
sealed class FontInspectionOutcome {
  const FontInspectionOutcome();
}

/// The result of [FontLibraryStore.importFile].
@immutable
sealed class FontImportOutcome {
  const FontImportOutcome();
}

/// The file can be imported; [existing] is set when the library already holds it.
final class FontInspected extends FontInspectionOutcome {
  /// Creates the result.
  const FontInspected(this.candidate, {this.existing});

  /// What was inspected.
  final FontCandidate candidate;

  /// The library entry with the same content, if any.
  final LibraryFont? existing;
}

/// The font is in the library.
final class FontImported extends FontImportOutcome {
  /// Creates the result.
  const FontImported(this.font, {this.duplicate = false});

  /// The library entry.
  final LibraryFont font;

  /// Whether the same file was already in the library (nothing was written).
  final bool duplicate;
}

/// The file was refused (by inspection or import).
final class FontImportRejected implements FontInspectionOutcome, FontImportOutcome {
  /// Creates the result.
  const FontImportRejected(this.reason, {this.sfnt});

  /// Why.
  final FontImportFailure reason;

  /// The inspector's error for [FontImportFailure.invalidFont] and inspector-detected types.
  final SfntError? sfnt;

  @override
  String toString() => 'FontImportRejected(${reason.name}${sfnt == null ? '' : ', $sfnt'})';
}

/// The caller's final check (`ui.loadFontFromList` in the app, AIS-25): true when the bytes load.
typedef FontLoadCheck = Future<bool> Function(Uint8List bytes);

/// The library of imported fonts (D-61; see the file header).
abstract class FontLibraryStore {
  /// The fonts, in import order.
  Future<List<LibraryFont>> list();

  /// The font with [id], or null.
  Future<LibraryFont?> byId(String id);

  /// Inspects a picked file without importing it, for the rights reminder (which needs
  /// [SfntInfo.embeddingRestricted]). [fileName] is the picked file's original name when the path
  /// does not carry it.
  Future<FontInspectionOutcome> inspectFile(String path, {String? fileName});

  /// Imports a picked file (see the file header). [displayName] defaults to
  /// [defaultFontDisplayName]. Throws [StoreFailure] for I/O problems.
  Future<FontImportOutcome> importFile(String path, {String? fileName, String? displayName, FontLoadCheck? canLoad});

  /// Renames the display name. Throws [ArgumentError] for an invalid name and [StoreFailure]
  /// `notFound` for an unknown id.
  Future<LibraryFont> rename(String id, String displayName);

  /// Deletes a font (a no-op for an unknown id). Projects using it fall back to Figtree.
  Future<void> delete(String id);

  /// How many projects use each font, from every project's `refs.json` (fonts no project uses are
  /// absent).
  Future<Map<String, int>> usage();

  /// The bytes of a library font (for `ui.loadFontFromList`). Throws [StoreFailure] `notFound`.
  Future<Uint8List> readFontBytes(String id);
}

/// The [FontLibraryStore] over [StoreFs] (see the file header).
final class FileFontLibraryStore implements FontLibraryStore {
  /// Creates the store.
  FileFontLibraryStore({
    required this.roots,
    required OwnedFileDeleter deleter,
    StoreFs fs = const LocalStoreFs(),
    DateTime Function()? clock,
    math.Random? random,
  })  : _fs = fs,
        _deleter = deleter,
        _clock = clock ?? DateTime.now,
        _random = random ?? math.Random.secure(),
        _atomic = AtomicFile(fs: fs, deleter: deleter, random: random);

  /// Index format id.
  static const String format = 'danaview.editor.fontLibrary';

  /// Index schema written by this build.
  static const int schema = 1;

  /// `<support>/danaview/editor/fonts`.
  static String directoryOf(StoreRoots roots) => p.join(roots.editorSupport, 'fonts');

  /// App roots.
  final StoreRoots roots;

  final StoreFs _fs;
  final OwnedFileDeleter _deleter;
  final DateTime Function() _clock;
  final math.Random _random;
  final AtomicFile _atomic;

  List<LibraryFont>? _fonts;
  bool _readOnly = false;
  Future<void> _tail = Future<void>.value();

  String get _dir => directoryOf(roots);
  String get _indexPath => p.join(_dir, 'index.json');
  String _pathOf(LibraryFont f) => p.join(_dir, f.fileName);

  @override
  Future<List<LibraryFont>> list() => _locked(() async => List.unmodifiable(await _load()));

  @override
  Future<LibraryFont?> byId(String id) => _locked(() async => _find(await _load(), id));

  @override
  Future<FontInspectionOutcome> inspectFile(String path, {String? fileName}) async {
    final read = await _readCandidate(path, fileName);
    if (read is FontImportRejected) return read;
    final (candidate, _) = read as (FontCandidate, Uint8List);
    return _locked(() async {
      final fonts = await _load();
      final existing = fonts.where((f) => f.sha256 == candidate.sha256).firstOrNull;
      if (existing == null && fonts.length >= maxLibraryFonts) return const FontImportRejected(FontImportFailure.libraryFull);
      return FontInspected(candidate, existing: existing);
    });
  }

  @override
  Future<FontImportOutcome> importFile(String path, {String? fileName, String? displayName, FontLoadCheck? canLoad}) async {
    final read = await _readCandidate(path, fileName);
    if (read is FontImportRejected) return read;
    final (candidate, bytes) = read as (FontCandidate, Uint8List);
    return _locked(() async {
      final fonts = await _load();
      final existing = fonts.where((f) => f.sha256 == candidate.sha256).firstOrNull;
      if (existing != null) return FontImported(existing, duplicate: true);
      if (fonts.any((f) => f.id == candidate.id)) {
        throw const StoreFailure(StoreFailureKind.io, 'font id collision');
      }
      if (fonts.length >= maxLibraryFonts) return const FontImportRejected(FontImportFailure.libraryFull);
      _checkWritable();
      if (canLoad != null && !await canLoad(bytes)) return const FontImportRejected(FontImportFailure.loadFailed);
      final font = LibraryFont(
        sha256: candidate.sha256,
        info: candidate.info,
        displayName: (displayName == null ? null : normalizeFontDisplayName(displayName)) ?? defaultFontDisplayName(candidate.info),
        sizeBytes: candidate.sizeBytes,
        importedAt: _clock().toUtc(),
      );
      final target = _pathOf(font);
      if (!(await _fs.stat(_dir)).exists) await _fs.createDirectory(_dir);
      final part = p.join(_dir, '.part-${_random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')}');
      try {
        await _fs.writeBytesSynced(part, bytes);
        await _fs.rename(part, target);
      } on SimulatedCrash {
        rethrow;
      } on Object {
        await _quietly(() => _deleter.delete(part));
        rethrow;
      }
      final next = [...fonts, font];
      try {
        await _writeIndex(next);
      } on SimulatedCrash {
        rethrow;
      } on Object {
        await _quietly(() => _deleter.delete(target));
        rethrow;
      }
      _fonts = next;
      return FontImported(font);
    });
  }

  @override
  Future<LibraryFont> rename(String id, String displayName) {
    final name = normalizeFontDisplayName(displayName);
    if (name == null) throw ArgumentError.value('(hidden)', 'displayName', 'must be 1-$maxFontDisplayNameLength characters');
    return _locked(() async {
      final fonts = await _load();
      final i = fonts.indexWhere((f) => f.id == id);
      if (i < 0) throw const StoreFailure(StoreFailureKind.notFound, 'font');
      if (fonts[i].displayName == name) return fonts[i];
      _checkWritable();
      final renamed = fonts[i].withDisplayName(name);
      final next = [...fonts]..[i] = renamed;
      await _writeIndex(next);
      _fonts = next;
      return renamed;
    });
  }

  @override
  Future<void> delete(String id) => _locked(() async {
        final fonts = await _load();
        final font = _find(fonts, id);
        if (font == null) return;
        _checkWritable();
        final next = [for (final f in fonts) if (f.id != id) f];
        await _writeIndex(next);
        _fonts = next;
        await _deleter.delete(_pathOf(font));
      });

  @override
  Future<Map<String, int>> usage() async {
    final out = <String, int>{};
    final projects = roots.projectsDir;
    if ((await _fs.stat(projects)).type != StoreEntityType.directory) return out;
    for (final e in await _fs.list(projects)) {
      if (e.type != StoreEntityType.directory) continue;
      final refs = p.join(e.path, 'refs.json');
      try {
        if ((await _fs.stat(refs)).type != StoreEntityType.file) continue;
        for (final id in decodeProjectRefsFonts(await _fs.readBytes(refs))) {
          out[id] = (out[id] ?? 0) + 1;
        }
      } on SimulatedCrash {
        rethrow;
      } on Object {
        // An unreadable refs.json counts nothing (the Projects scan rebuilds it).
      }
    }
    return out;
  }

  @override
  Future<Uint8List> readFontBytes(String id) => _locked(() async {
        final font = _find(await _load(), id);
        if (font == null) throw const StoreFailure(StoreFailureKind.notFound, 'font');
        return _fs.readBytes(_pathOf(font));
      });

  // ------------------------------------------------------------------- internals

  Future<T> _locked<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static LibraryFont? _find(List<LibraryFont> fonts, String id) => fonts.where((f) => f.id == id).firstOrNull;

  void _checkWritable() {
    if (_readOnly) throw const StoreFailure(StoreFailureKind.newerSchema, 'font index');
  }

  /// Validates and hashes a picked file: (candidate, bytes) or a rejection.
  Future<Object> _readCandidate(String path, String? fileName) async {
    final ext = p.extension(fileName ?? path).toLowerCase();
    if (ext != '.ttf' && ext != '.otf') return const FontImportRejected(FontImportFailure.unsupportedType);
    final stat = await _fs.stat(path);
    if (stat.type != StoreEntityType.file) throw const StoreFailure(StoreFailureKind.notFound, 'font file');
    if (stat.size > maxFontFileBytes) return const FontImportRejected(FontImportFailure.tooLarge);
    final bytes = await _fs.readBytes(path);
    switch (inspectSfnt(bytes)) {
      case SfntRejected(:final error):
        return FontImportRejected(
          switch (error.code) {
            SfntErrorCode.tooLarge => FontImportFailure.tooLarge,
            SfntErrorCode.fontCollection || SfntErrorCode.woff || SfntErrorCode.woff2 || SfntErrorCode.notSfnt =>
              FontImportFailure.unsupportedType,
            _ => FontImportFailure.invalidFont,
          },
          sfnt: error,
        );
      case SfntAccepted(:final info):
        final sha = sha256.convert(bytes).toString();
        return (FontCandidate(sha256: sha, info: info, sizeBytes: bytes.length), bytes);
    }
  }

  Future<void> _writeIndex(List<LibraryFont> fonts) => _atomic.write(
        _indexPath,
        Uint8List.fromList(utf8.encode(jsonEncode({
          'format': format,
          'schema': schema,
          'fonts': [for (final f in fonts) f.toJson()],
        }))),
      );

  static Map<String, Object?>? _indexJson(Uint8List bytes) {
    try {
      final j = jsonDecode(utf8.decode(bytes));
      if (j is Map<String, Object?> && j['format'] == format && j['schema'] is int && j['fonts'] is List<Object?>) return j;
    } on Object {
      // Not an index.
    }
    return null;
  }

  Future<List<LibraryFont>> _load() async {
    final cached = _fonts;
    if (cached != null) return cached;
    Map<String, Object?>? index;
    try {
      index = _indexJson((await _atomic.read(_indexPath, isValid: (b) => _indexJson(b) != null)).bytes);
    } on StoreFailure catch (e) {
      if (e.kind != StoreFailureKind.notFound && e.kind != StoreFailureKind.corrupt) rethrow;
    }
    final files = await _libraryFiles();
    if (index == null) return _fonts = await _rebuild(files);

    _readOnly = (index['schema']! as int) > schema;
    final fonts = <LibraryFont>[];
    final seen = <String>{};
    var dropped = false;
    for (final e in index['fonts']! as List<Object?>) {
      final f = LibraryFont.tryFromJson(e);
      if (f == null || !seen.add(f.id) || !files.names.contains(f.fileName)) {
        dropped = true; // malformed, duplicate, or its file is gone
        continue;
      }
      fonts.add(f);
    }
    if (!_readOnly) {
      // Leftovers of an import or delete that did not finish.
      final listed = {for (final f in fonts) f.fileName};
      for (final name in files.names) {
        if (!listed.contains(name)) await _quietly(() => _deleter.delete(p.join(_dir, name)));
      }
      for (final part in files.parts) {
        await _quietly(() => _deleter.delete(p.join(_dir, part)));
      }
      if (dropped) await _quietly(() => _writeIndex(fonts));
    }
    return _fonts = fonts;
  }

  /// No valid index: rebuild it from the font files (each re-inspected, its hash checked).
  Future<List<LibraryFont>> _rebuild(({Set<String> names, Set<String> parts}) files) async {
    final fonts = <LibraryFont>[];
    for (final name in files.names.toList()..sort()) {
      final path = p.join(_dir, name);
      try {
        final bytes = await _fs.readBytes(path);
        final sha = sha256.convert(bytes).toString();
        final inspection = inspectSfnt(bytes);
        if (inspection is SfntAccepted && '$sha.${inspection.info.fileExtension}' == name && fonts.length < maxLibraryFonts) {
          final modified = (await _fs.stat(path)).modified ?? _clock();
          fonts.add(LibraryFont(
            sha256: sha,
            info: inspection.info,
            displayName: defaultFontDisplayName(inspection.info),
            sizeBytes: bytes.length,
            importedAt: modified.toUtc(),
          ));
        } else {
          await _quietly(() => _deleter.delete(path));
        }
      } on SimulatedCrash {
        rethrow;
      } on StoreFailure {
        // Unreadable now: leave it for the next load.
      }
    }
    fonts.sort((a, b) => a.importedAt.compareTo(b.importedAt));
    for (final part in files.parts) {
      await _quietly(() => _deleter.delete(p.join(_dir, part)));
    }
    if (fonts.isNotEmpty) await _quietly(() => _writeIndex(fonts));
    return fonts;
  }

  Future<({Set<String> names, Set<String> parts})> _libraryFiles() async {
    final names = <String>{}, parts = <String>{};
    if ((await _fs.stat(_dir)).type != StoreEntityType.directory) return (names: names, parts: parts);
    for (final e in await _fs.list(_dir)) {
      if (e.type != StoreEntityType.file) continue;
      final name = p.basename(e.path);
      if (_fontFilePattern.hasMatch(name)) {
        names.add(name);
      } else if (name.startsWith('.part-')) {
        parts.add(name);
      }
    }
    return (names: names, parts: parts);
  }

  static Future<void> _quietly(Future<void> Function() body) async {
    try {
      await body();
    } on SimulatedCrash {
      rethrow;
    } on Object {
      // Best effort.
    }
  }
}
