import 'dart:io';
import 'dart:isolate';

import 'package:danaview_documents/danaview_documents.dart' show SignatureStore;
import 'package:danaview_library/danaview_library.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/files/library_store_providers.dart' show libraryStoreProvider;
import '../library/organise/organise_providers.dart' show libraryOrganiserProvider;
import '../library/thumbs/thumb_disk_cache.dart' show IoThumbDiskCache;
import '../library/thumbs/thumbnail_providers.dart' show thumbnailServiceProvider;
import '../library/thumbs/thumbnail_service.dart' show ThumbnailService;
import 'storage_usage.dart' show FolderUsage;

/// The Danaview library split the way the Storage screen lists it.
enum StorageLibraryType {
  videos,
  photos,
  documents,

  /// Audio, other files, and kinds a newer Danaview adds.
  other;

  /// The type [kind] is listed under.
  static StorageLibraryType of(FileKind kind) => switch (kind) {
        FileKind.video => videos,
        FileKind.photo => photos,
        FileKind.document => documents,
        FileKind.audio || FileKind.other => other,
      };
}

/// What the Danaview library (`library.db` and its files) holds.
@immutable
class LibraryInventory {
  const LibraryInventory({this.byType = const {}, this.trash = const FolderUsage(), this.databaseBytes = 0, this.recentFiles = 0});

  /// Files outside Recently deleted, per type (missing types hold nothing).
  final Map<StorageLibraryType, FolderUsage> byType;

  /// Files in Recently deleted (they still use space for 30 days).
  final FolderUsage trash;

  /// `library.db` and its journal.
  final int databaseBytes;

  /// How many photos, documents and other files Recents lists.
  final int recentFiles;

  /// The usage of [type].
  FolderUsage of(StorageLibraryType type) => byType[type] ?? const FolderUsage();
}

/// Everything the Files & Media Home keeps on the device, measured together.
@immutable
class StorageInventory {
  const StorageInventory({this.library, this.thumbnails, this.signatures});

  /// Null without the library (DANAVIEW_FILES_HOME off).
  final LibraryInventory? library;

  /// The thumbnail and preview cache (photos, videos, documents); null without it.
  final FolderUsage? thumbnails;

  /// Saved signatures ([FolderUsage.files] is the count); null where signing isn't wired.
  final FolderUsage? signatures;

  /// Nothing measured (no library, no cache, no signatures).
  static const StorageInventory none = StorageInventory();
}

/// Measures and clears what the Files & Media Home stores: the library by type, Recently deleted,
/// the thumbnail cache, Recents and saved signatures. Library files themselves are only ever
/// removed by [emptyTrash], which empties Recently deleted; nothing here deletes a live file.
///
/// Sizes are computed on a background isolate (the database query and the folder walk); widget
/// tests override [storageInventoryServiceProvider] with a fake.
class StorageInventoryService {
  StorageInventoryService({this.store, this.thumbnails, this.organiser, this.signatures, this.background = true});

  /// The library store; null with DANAVIEW_FILES_HOME off.
  final LibraryStore? store;

  /// The thumbnail service; null with DANAVIEW_FILES_HOME off.
  final ThumbnailService? thumbnails;

  /// Recents; null without a store.
  final LibraryOrganiser? organiser;

  /// Saved signatures; null where signing isn't wired.
  final SignatureStore? signatures;

  /// Whether measuring runs on a background isolate (tests over a real store pass false).
  final bool background;

  /// Folders inside the app's cache that this service measures and clears itself, so the
  /// Storage screen's "Temporary files" leaves them out.
  Set<String> get ownedCachePaths => {if (_thumbsRoot case final root?) root};

  String? get _thumbsRoot => switch (thumbnails?.disk) {
        final IoThumbDiskCache disk => disk.root,
        _ => null,
      };

  Future<StorageInventory> measure() async {
    final (library, thumbs, signed) = await (_measureLibrary(), _measureThumbnails(), _measureSignatures()).wait;
    return StorageInventory(library: library, thumbnails: thumbs, signatures: signed);
  }

  Future<LibraryInventory?> _measureLibrary() async {
    final store = this.store;
    if (store == null) return null;
    final path = store.paths.databasePath;
    if (background) {
      try {
        return await Isolate.run(() => readLibraryInventory(path));
      } catch (e) {
        debugPrint('[Storage] Library measure on a background isolate failed: ${e.runtimeType}');
      }
    }
    try {
      return _inventoryOf(store.reader, path);
    } catch (e) {
      debugPrint('[Storage] Library measure failed: ${e.runtimeType}');
      return const LibraryInventory();
    }
  }

  /// Opens a read-only connection to the library at [databasePath] and measures it (runs on a
  /// background isolate).
  @visibleForTesting
  static LibraryInventory readLibraryInventory(String databasePath) {
    final db = openLibraryReadConnection(databasePath);
    try {
      return _inventoryOf(LibraryReader(db), databasePath);
    } finally {
      db.dispose();
    }
  }

  static LibraryInventory _inventoryOf(LibraryReader reader, String databasePath) {
    final counts = <StorageLibraryType, (int, int)>{};
    for (final MapEntry(key: code, value: usage) in reader.liveUsageByKind().entries) {
      final type = StorageLibraryType.of(FileKind.decode(code));
      final (files, bytes) = counts[type] ?? (0, 0);
      counts[type] = (files + usage.count, bytes + usage.bytes);
    }
    final total = reader.storageUsage();
    var database = 0;
    for (final suffix in const ['', '-wal', '-shm']) {
      try {
        final file = File('$databasePath$suffix');
        if (file.existsSync()) database += file.lengthSync();
      } catch (_) {
        // Unreadable: left out.
      }
    }
    return LibraryInventory(
      byType: {for (final MapEntry(:key, value: (files, bytes)) in counts.entries) key: FolderUsage(files: files, bytes: bytes)},
      trash: FolderUsage(files: total.trashedCount, bytes: total.trashedBytes),
      databaseBytes: database,
      recentFiles: reader.recentsCount(),
    );
  }

  Future<FolderUsage?> _measureThumbnails() async {
    final root = _thumbsRoot;
    if (root == null) return null;
    try {
      final usage = background ? await Isolate.run(() => IoThumbDiskCache(root).usage()) : await IoThumbDiskCache(root).usage();
      return FolderUsage(files: usage.files, bytes: usage.bytes);
    } catch (e) {
      debugPrint('[Storage] Thumbnail measure failed: ${e.runtimeType}');
      return const FolderUsage(complete: false);
    }
  }

  Future<FolderUsage?> _measureSignatures() async {
    final store = signatures;
    if (store == null) return null;
    try {
      final saved = await store.list();
      var bytes = 0;
      var complete = true;
      for (final signature in saved) {
        try {
          bytes += await File(signature.path).length();
        } catch (_) {
          complete = false;
        }
      }
      return FolderUsage(files: saved.length, bytes: bytes, complete: complete);
    } catch (e) {
      debugPrint('[Storage] Signature measure failed: ${e.runtimeType}');
      return const FolderUsage(complete: false);
    }
  }

  /// Removes everything in Recently deleted for good and returns the bytes it held.
  Future<int> emptyTrash() async {
    final store = this.store;
    if (store == null) return 0;
    final before = store.reader.storageUsage().trashedBytes;
    await store.write((w, _) => w.emptyTrash());
    return before;
  }

  /// Deletes every cached thumbnail and preview (made again when shown) and returns the bytes.
  Future<int> clearThumbnails() async {
    final service = thumbnails;
    final disk = service?.disk;
    if (service == null || disk is! IoThumbDiskCache) return 0;
    final before = (await disk.usage()).bytes;
    service.trimMemory();
    await disk.clear();
    return before;
  }

  /// Clears Recents; the files stay.
  Future<void> clearRecentFiles() async => organiser?.clearRecents();

  /// Deletes every saved signature.
  Future<void> deleteSignatures() async => signatures?.deleteAll();
}

/// The saved signatures of the PDF sign tool, for the Storage screen; the app root overrides it
/// where signing is wired.
final storageSignatureStoreProvider = Provider<SignatureStore?>((ref) => null);

/// Measures the Files & Media Home's storage; override with a fake in tests.
final storageInventoryServiceProvider = Provider<StorageInventoryService>((ref) {
  return StorageInventoryService(
    store: ref.watch(libraryStoreProvider),
    thumbnails: ref.watch(thumbnailServiceProvider),
    organiser: ref.watch(libraryOrganiserProvider),
    signatures: ref.watch(storageSignatureStoreProvider),
  );
});
