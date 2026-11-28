// OWNER: HOM-17
//
// Riverpod providers of the library store (ARCH v1.2 §5.2–§5.4). The app root opens the store
// (lib/wiring/files_home_wiring.dart) and overrides [libraryStoreProvider]; until then, or when it
// could not be opened, every provider here yields null or empty. [libraryRevisionProvider] ticks
// after every write, so folder screens, filters and the Settings sizes re-read in the same frame.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_library/dovo_library.dart';

export 'package:dovo_library/dovo_library.dart'
    show
        BackupFlagPort,
        FileKind,
        ImportedFileInfo,
        LibraryRootStyle,
        LibraryStorageUsage,
        LibraryStore,
        NoBackupFlagPort,
        TrashedItem,
        daysLeftUntil,
        libraryRootIn;

/// The open library store, or null (not opened yet, or it could not be). The app root overrides it.
final libraryStoreProvider = Provider<LibraryStore?>((ref) => null);

/// Counts the writes since the store opened (0 without a store).
final libraryRevisionProvider = StreamProvider<int>((ref) {
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return Stream<int>.value(0);
  return _revisionStream(store);
});

Stream<int> _revisionStream(LibraryStore store) async* {
  var revision = 0;
  yield revision;
  await for (final _ in store.changes) {
    yield ++revision;
  }
}

/// Library sizes for Settings › Library storage (null without a store).
final libraryStorageUsageProvider = Provider<LibraryStorageUsage?>((ref) {
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return null;
  ref.watch(libraryRevisionProvider);
  return store.reader.storageUsage();
});

/// The Recently deleted rows, newest deletion first (empty without a store).
final recentlyDeletedProvider = Provider<List<TrashedItem>>((ref) {
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return const [];
  ref.watch(libraryRevisionProvider);
  return store.reader.recentlyDeleted();
});
