// OWNER: VED-02
//
// The `.dnphoto` repository (ARCH v1.2 §5.7, V2-10): one directory per recipe,
//
//   <support>/danaview/editor/photos/<photoId>/recipe.dnphoto
//
// in the editor's app-private store (never next to the original, never in a linked folder; backup
// rules as the editor's project bundles, v1.1 ARCH §8.1). Every write goes through `AtomicFile`
// over `StoreFs` (tmp + fsync + rename, `.bak` kept), so a crash at any step leaves the old or the
// new recipe readable; every delete goes through `OwnedFileDeleter`. Ids are checked against the
// strict [PhotoId.isValid] shape before any path is built, and every path is checked to lie inside
// the photos directory, so the store never reads or writes elsewhere.
//
// Opening never writes. A recipe written by a newer schema opens read-only and is never saved,
// duplicated or overwritten here ([PhotoStoreFailure.newerSchema]); one whose `minReader` is newer
// is refused ([PhotoFormatIssue.needsNewerApp]). Nothing here logs ids of sources, paths or values
// (ARCH v1.2 rule 30).

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../codec/migrations/migrations.dart' show SchemaCompatibility;
import '../photo/codec/photo_document.dart';
import '../photo/codec/photo_header.dart';
import '../photo/codec/photo_json_codec.dart' show PhotoDecodeCodes, PhotoDecodeWarning;
import '../photo/model/photo_ids.dart';
import '../photo/model/photo_recipe.dart';
import '../photo/model/photo_source.dart';
import 'atomic_file.dart';
import 'owned_file_deleter.dart';
import 'store_fs.dart';
import 'store_roots.dart';

/// Why a [PhotoStore] operation failed.
enum PhotoStoreFailure {
  /// No recipe with that id.
  notFound,

  /// The id is not a well-formed photo id (never turned into a path).
  invalidId,

  /// The stored recipe was written by a newer schema: read-only here.
  newerSchema,

  /// A recipe with that id exists already.
  exists,
}

/// A failed [PhotoStore] operation (I/O failures surface as [StoreFailure], unreadable documents
/// as [PhotoFormatException]).
@immutable
final class PhotoStoreException implements Exception {
  /// Creates the exception.
  const PhotoStoreException(this.failure);

  /// What failed.
  final PhotoStoreFailure failure;

  @override
  String toString() => 'PhotoStoreException(${failure.name})';
}

/// A recipe opened from the store.
@immutable
final class PhotoOpenResult {
  /// Creates a result.
  const PhotoOpenResult({required this.read, required this.source});

  /// The decoded document.
  final PhotoDocumentRead read;

  /// Which copy it came from (`main`, or a fallback after a crash).
  final AtomicSource source;

  /// The recipe.
  PhotoRecipe get recipe => read.recipe;

  /// Whether this build must not save it.
  bool get readOnly => read.readOnly;

  /// Repairs made while decoding.
  List<PhotoDecodeWarning> get warnings => read.warnings;

  /// Whether the main file was missing or damaged and a fallback copy was read.
  bool get recovered => source != AtomicSource.main;
}

/// One stored recipe as listed (header only; the body is not decoded).
@immutable
final class PhotoListEntry {
  /// Creates an entry.
  const PhotoListEntry({required this.id, required this.compatibility, this.savedAt});

  /// The recipe id.
  final PhotoId id;

  /// When it was last saved, when recorded.
  final DateTime? savedAt;

  /// What this build may do with it (from the header).
  final SchemaCompatibility compatibility;

  @override
  bool operator ==(Object other) => other is PhotoListEntry && other.id == id && other.savedAt == savedAt && other.compatibility == compatibility;

  @override
  int get hashCode => Object.hash(id, savedAt, compatibility);

  @override
  String toString() => 'PhotoListEntry($id, ${compatibility.name})';
}

/// The `.dnphoto` repository (see the file header).
abstract interface class PhotoStore {
  /// Creates and saves a new recipe for [source] (with a new id). [template] supplies the
  /// adjustments (a preset or a copy); its id and source are replaced.
  Future<PhotoRecipe> create(PhotoSource source, {PhotoRecipe? template});

  /// Opens a recipe. Throws [PhotoStoreException] (`notFound`, `invalidId`), [PhotoFormatException]
  /// (`needsNewerApp`, or no intact copy decodes) or [StoreFailure]. Never writes.
  Future<PhotoOpenResult> open(PhotoId id);

  /// Saves [recipe] (creating its directory when new). Throws [PhotoStoreException]
  /// (`newerSchema` when the stored copy is newer, `invalidId`) or [StoreFailure].
  Future<void> save(PhotoRecipe recipe);

  /// Copies a recipe under a new id and saves the copy.
  Future<PhotoRecipe> duplicate(PhotoId id);

  /// Deletes a recipe and its directory (a no-op when absent). The original photo is never touched.
  Future<void> delete(PhotoId id);

  /// Every stored recipe, newest save first.
  Future<List<PhotoListEntry>> list();
}

/// The [PhotoStore] over [StoreFs] (see the file header).
final class FilePhotoStore implements PhotoStore {
  /// Creates the store. [appVersion] is written into each header (`app`).
  FilePhotoStore({
    required this.roots,
    required OwnedFileDeleter deleter,
    StoreFs fs = const LocalStoreFs(),
    this.appVersion,
    DateTime Function()? clock,
    math.Random? random,
  })  : _fs = fs,
        _deleter = deleter,
        _clock = clock ?? DateTime.now,
        _random = random ?? math.Random.secure(),
        _atomic = AtomicFile(fs: fs, deleter: deleter, random: random);

  /// File name of the recipe inside its directory.
  static const String recipeFileName = 'recipe.dnphoto';

  /// App roots.
  final StoreRoots roots;

  /// Written into each header, or null.
  final String? appVersion;

  final StoreFs _fs;
  final OwnedFileDeleter _deleter;
  final DateTime Function() _clock;
  final math.Random _random;
  final AtomicFile _atomic;

  /// `<support>/danaview/editor/photos`.
  static String photosDirOf(StoreRoots roots) => p.join(roots.editorSupport, 'photos');

  /// The photos directory of these roots.
  String get photosDir => photosDirOf(roots);

  /// The directory of recipe [id]. Throws [PhotoStoreException] (`invalidId`) for a malformed id.
  String photoDir(String id) {
    if (!PhotoId.isValid(id)) throw const PhotoStoreException(PhotoStoreFailure.invalidId);
    final dir = p.join(photosDir, id);
    if (!p.isWithin(photosDir, dir)) throw const PhotoStoreException(PhotoStoreFailure.invalidId);
    return dir;
  }

  /// The recipe file of [id].
  String recipePath(String id) => p.join(photoDir(id), recipeFileName);

  @override
  Future<PhotoRecipe> create(PhotoSource source, {PhotoRecipe? template}) async {
    PhotoId id;
    do {
      id = PhotoId.mint(_random);
    } while ((await _fs.stat(photoDir(id))).exists);
    final recipe = template == null ? PhotoRecipe(id: id, source: source) : template.copyWith(id: id, source: source);
    await _write(recipe);
    return recipe;
  }

  @override
  Future<PhotoOpenResult> open(PhotoId id) async {
    final path = recipePath(id);
    final AtomicRead r;
    try {
      r = await _atomic.read(path, isValid: PhotoDocument.isIntact);
    } on StoreFailure catch (e) {
      if (e.kind == StoreFailureKind.notFound) throw const PhotoStoreException(PhotoStoreFailure.notFound);
      if (e.kind == StoreFailureKind.corrupt) throw const PhotoFormatException(PhotoFormatIssue.badBody, 'no intact copy');
      rethrow;
    }
    final read = PhotoDocument.decode(r.bytes, fallbackId: id);
    // A body whose id differs from its directory is repaired to the directory's id: the
    // directory is what the store and every reference resolve.
    final fixed = read.recipe.id == id
        ? read
        : PhotoDocumentRead(
            recipe: read.recipe.copyWith(id: id),
            header: read.header,
            compatibility: read.compatibility,
            warnings: [...read.warnings, const PhotoDecodeWarning(PhotoDecodeCodes.idRepaired, 'id')],
            migratedFrom: read.migratedFrom,
          );
    return PhotoOpenResult(read: fixed, source: r.source);
  }

  @override
  Future<void> save(PhotoRecipe recipe) async {
    final path = recipePath(recipe.id);
    final stored = await _storedCompatibility(path);
    if (stored == SchemaCompatibility.readOnlyNewer || stored == SchemaCompatibility.needsNewerApp) {
      throw const PhotoStoreException(PhotoStoreFailure.newerSchema);
    }
    await _write(recipe);
  }

  @override
  Future<PhotoRecipe> duplicate(PhotoId id) async {
    final opened = await open(id);
    if (opened.readOnly) throw const PhotoStoreException(PhotoStoreFailure.newerSchema);
    return create(opened.recipe.source, template: opened.recipe);
  }

  @override
  Future<void> delete(PhotoId id) => _deleter.delete(photoDir(id), recursive: true);

  @override
  Future<List<PhotoListEntry>> list() async {
    final dir = photosDir;
    if ((await _fs.stat(dir)).type != StoreEntityType.directory) return const [];
    final out = <PhotoListEntry>[];
    for (final e in await _fs.list(dir)) {
      final name = p.basename(e.path);
      if (e.type != StoreEntityType.directory || !PhotoId.isValid(name)) continue;
      final header = await _bestHeader(recipePath(name));
      if (header == null) continue;
      out.add(PhotoListEntry(
        id: PhotoId(name),
        savedAt: header.savedAt,
        compatibility: photoMigrations.classify(schema: header.schema, minReader: header.minReader),
      ));
    }
    out.sort((a, b) {
      final at = a.savedAt, bt = b.savedAt;
      if (at != null && bt != null && at != bt) return bt.compareTo(at);
      if ((at == null) != (bt == null)) return at == null ? 1 : -1;
      return a.id.compareTo(b.id);
    });
    return out;
  }

  Future<void> _write(PhotoRecipe recipe) async {
    final path = recipePath(recipe.id);
    final Uint8List bytes = PhotoDocument.encode(recipe, app: appVersion, savedAt: _clock());
    await _atomic.write(path, bytes);
  }

  /// The compatibility of the best stored copy, or null when there is none (or none is intact).
  Future<SchemaCompatibility?> _storedCompatibility(String path) async {
    final header = await _bestHeader(path);
    return header == null ? null : photoMigrations.classify(schema: header.schema, minReader: header.minReader);
  }

  Future<PhotoHeader?> _bestHeader(String path) async {
    try {
      final r = await _atomic.read(path, isValid: PhotoDocument.isIntact);
      return PhotoDocument.readHeader(r.bytes);
    } on StoreFailure catch (e) {
      if (e.kind == StoreFailureKind.notFound || e.kind == StoreFailureKind.corrupt) return null;
      rethrow;
    } on PhotoFormatException {
      return null;
    }
  }
}
