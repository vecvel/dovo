// The downloaded content fonts (ARCH §17.8, ENGINE_TODO §7.5). Only Figtree ships in the app; every
// other family of dovo_render's catalog downloads on demand from its pinned upstream URL
// and lands in `<dir>/<family dir>/` of the store's folder (the app passes one in Application
// Support, which iOS never purges, excluded from backups since it can be downloaded again):
//
// * [ContentFontStore.initialize] finds the families whose files are complete on disk (a file only
//   lands there after its SHA-256 matched, through an atomic rename), so they work offline.
// * [ContentFontStore.ensureReady] makes a family usable: bundled families are ready at once; a
//   downloaded one registers its files with the engine; any other downloads first (resumable
//   partials, retries and the hash check of `package:dovo_data/download.dart`), then the store
//   hashes the part once more, moves it into place and registers it. Requests for the same family
//   share one job; at most [ContentFontStore.maxParallel] families download at once, and a
//   [priority] request (a pick, a project or an export that needs the font) jumps the queue.
// * Fonts register under the family the catalog resolves (`packages/dovo_render/<Family>`), with
//   Flutter's FontLoader. The export renders text sprites with the same engine (dart:ui), so a
//   registered family is what the export draws too; the native engine only receives the sprites.
// * Failures are kept per family (offline, server, checksum, …) until the next request.
//
// Wiring: [contentFontStoreProvider] is the app's store over the editor runtime's
// `StoreRoots.contentFontsDir` (null without a runtime: only Figtree is ready);
// [contentFontReadyIdsProvider] follows its ready families, and `fontCatalogProvider` builds on it,
// so the preview, the picker and the export resolve a family to itself once it is ready (Figtree
// before). [projectContentFontsProvider] downloads the catalog fonts the open project uses when the
// editor opens; the export waits for them too and fails with a clear message when they can't be
// downloaded (never a silent substitute).
//
// Nothing here logs family names, paths or URLs.

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/download.dart';
import 'package:dovo_render/fonts.dart';
import 'package:dovo_render/plan.dart' show ProjectId;
import 'package:dovo_video/core/model.dart' show EditProject;
import 'package:dovo_video/core/store.dart' show fontIdsOf;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/editor_bootstrap.dart' show editorRuntimeProvider;
import '../../app/editor_providers.dart' show editorControllerProvider;

export 'package:dovo_data/download.dart' show DownloadFailureKind, DownloadTransferConfig;

/// Downloads [target] into its partial (verified), reporting the bytes written to [onProgress].
/// Throws [DownloadFailure] or another error [VerifiedDownload.kindOf] classifies.
typedef ContentFontFetch = Future<void> Function(DownloadTarget target, DownloadProgress onProgress);

/// Registers the font files [files] under [family] with the engine.
typedef ContentFontRegistrar = Future<void> Function(String family, List<Uint8List> files);

/// The production registrar: one [FontLoader] per family.
Future<void> registerContentFontFiles(String family, List<Uint8List> files) async {
  final loader = FontLoader(family);
  for (final f in files) {
    loader.addFont(Future<ByteData>.value(ByteData.sublistView(f)));
  }
  await loader.load();
}

/// Where a family stands on this device.
enum ContentFontState {
  /// Usable now (shipped, or downloaded and registered).
  ready,

  /// The files are on the device; registering takes a moment.
  downloaded,

  /// Not on the device.
  notDownloaded,

  /// Downloading ([ContentFontStatus.progress]).
  downloading,

  /// The last download or registration failed ([ContentFontStatus.failure]).
  failed,
}

/// The state of one family.
@immutable
final class ContentFontStatus {
  /// Creates a status.
  const ContentFontStatus(this.state, {this.progress = 0, this.failure});

  /// Ready.
  static const ContentFontStatus ready = ContentFontStatus(ContentFontState.ready);

  /// On the device, not registered yet.
  static const ContentFontStatus downloaded = ContentFontStatus(ContentFontState.downloaded);

  /// Not on the device.
  static const ContentFontStatus notDownloaded = ContentFontStatus(ContentFontState.notDownloaded);

  /// The state.
  final ContentFontState state;

  /// Download progress, 0…1 (while [ContentFontState.downloading]).
  final double progress;

  /// Why the last attempt failed (while [ContentFontState.failed]).
  final DownloadFailureKind? failure;

  /// Whether the family renders as itself now.
  bool get isReady => state == ContentFontState.ready;

  /// Whether the family is on the device (ready or registering).
  bool get isOnDevice => state == ContentFontState.ready || state == ContentFontState.downloaded;

  /// Whether the last attempt failed because the device is offline.
  bool get isOffline => failure == DownloadFailureKind.offline;

  @override
  bool operator ==(Object other) => other is ContentFontStatus && other.state == state && other.progress == progress && other.failure == failure;

  @override
  int get hashCode => Object.hash(state, progress, failure);

  @override
  String toString() =>
      'ContentFontStatus(${state.name}${state == ContentFontState.downloading ? ' $progress' : ''}${failure == null ? '' : ' ${failure!.name}'})';
}

/// The content fonts on this device (file header).
class ContentFontStore extends ChangeNotifier {
  /// A store over [directory]. [fetch] downloads one file (default: a [VerifiedDownload] with
  /// [config]); [register] hands the files to the engine.
  ContentFontStore({
    required this.directory,
    ContentFontFetch? fetch,
    ContentFontRegistrar register = registerContentFontFiles,
    DownloadTransferConfig config = const DownloadTransferConfig(),
    List<ContentFontFamily>? families,
  })  : _fetch = fetch ?? ((target, onProgress) => VerifiedDownload(config: config).fetch(target, onProgress: onProgress)),
        _register = register,
        families = List.unmodifiable(families ?? allContentFontFamilies);

  /// Downloads running at once.
  static const int maxParallel = 3;

  /// The folder the downloaded families live in.
  final String directory;

  /// The families this store serves (the whole catalog by default).
  final List<ContentFontFamily> families;

  final ContentFontFetch _fetch;
  final ContentFontRegistrar _register;
  final Map<String, ContentFontStatus> _status = {};
  final Map<String, Future<bool>> _jobs = {};
  final List<_Queued> _queue = [];
  int _running = 0;
  Future<void>? _initialized;
  bool _disposed = false;

  /// The family with [id] in this store, or null.
  ContentFontFamily? familyOf(String id) {
    for (final f in families) {
      if (f.id == id) return f;
    }
    return null;
  }

  /// The status of [id] (bundled families are ready; unknown ids are not downloaded).
  ContentFontStatus statusOf(String id) {
    final family = familyOf(id);
    if (family == null) return ContentFontStatus.notDownloaded;
    if (family.isBundled) return ContentFontStatus.ready;
    return _status[id] ?? ContentFontStatus.notDownloaded;
  }

  /// Ids of the families that render as themselves now (the bundled ones included).
  Set<String> get readyIds => {
        for (final f in families)
          if (statusOf(f.id).isReady) f.id,
      };

  /// Whether the last failed download of any family failed because the device was offline.
  bool get offline => _status.values.any((s) => s.state == ContentFontState.failed && s.isOffline);

  /// The final path of [file] of [family].
  String pathOf(ContentFontFamily family, ContentFontFile file) => '$directory/${family.dir}/${file.name}';

  DownloadTarget _targetOf(ContentFontFamily family, ContentFontFile file) {
    final path = pathOf(family, file);
    return DownloadTarget(
      url: file.url,
      bytes: file.bytes,
      sha256: file.sha256,
      partPath: '$path.part',
      sidecarPath: '$path.part.json',
      revision: contentFontCatalogRevision,
    );
  }

  /// Finds the families already on the device (once; later calls wait for the first).
  Future<void> initialize() => _initialized ??= _scan();

  Future<void> _scan() async {
    for (final f in families) {
      if (f.isBundled || _status.containsKey(f.id)) continue;
      if (await _complete(f)) _status[f.id] = ContentFontStatus.downloaded;
    }
    _notify();
  }

  Future<bool> _complete(ContentFontFamily family) async {
    for (final file in family.files) {
      final f = File(pathOf(family, file));
      try {
        if (!await f.exists() || await f.length() != file.bytes) return false;
      } on FileSystemException {
        return false;
      }
    }
    return true;
  }

  /// Makes [id] usable (file header); true when it renders as itself afterwards. A [priority]
  /// request starts before queued ones. Unknown ids are false.
  Future<bool> ensureReady(String id, {bool priority = false}) {
    final family = familyOf(id);
    if (family == null) return Future.value(false);
    if (family.isBundled || _status[id]?.isReady == true) return Future.value(true);
    final running = _jobs[id];
    if (running != null) {
      if (priority) _promote(id);
      return running;
    }
    final job = _run(family, priority);
    _jobs[id] = job;
    return job;
  }

  /// [ensureReady] for every id of [ids] at priority; the ids that are still not ready.
  Future<Set<String>> ensureAllReady(Iterable<String> ids) async {
    final wanted = {
      for (final id in ids)
        if (familyOf(id) != null) id
    };
    final results = await Future.wait([for (final id in wanted) ensureReady(id, priority: true)]);
    return {
      for (final (i, id) in wanted.indexed)
        if (!results[i]) id,
    };
  }

  Future<bool> _run(ContentFontFamily family, bool priority) async {
    try {
      await initialize();
      if (_status[family.id]?.state != ContentFontState.downloaded) {
        _set(family.id, const ContentFontStatus(ContentFontState.downloading));
        await _slot(family.id, priority);
        try {
          await _download(family);
        } finally {
          _release();
        }
      }
      final bytes = [for (final file in family.files) await File(pathOf(family, file)).readAsBytes()];
      await _register(family.packagedFamily, bytes);
      _set(family.id, ContentFontStatus.ready);
      return true;
    } on Object catch (e) {
      _set(family.id, ContentFontStatus(ContentFontState.failed, failure: VerifiedDownload.kindOf(e)));
      return false;
    } finally {
      // The job itself never throws; dropping it only ends the dedupe.
      _jobs.remove(family.id)?.ignore();
    }
  }

  Future<void> _download(ContentFontFamily family) async {
    await Directory('$directory/${family.dir}').create(recursive: true);
    final total = family.downloadBytes;
    var before = 0;
    for (final file in family.files) {
      final path = pathOf(family, file);
      if (await File(path).exists() && await File(path).length() == file.bytes) {
        before += file.bytes;
        continue;
      }
      final target = _targetOf(family, file);
      final base = before;
      await _fetch(target, (written, {required force}) {
        final p = total == 0 ? 0.0 : ((base + written) / total).clamp(0.0, 1.0);
        final current = _status[family.id];
        // Whole percent steps only, so a fast download does not rebuild the picker per chunk.
        if (current == null || (p * 100).floor() != (current.progress * 100).floor() || force) {
          _set(family.id, ContentFontStatus(ContentFontState.downloading, progress: p));
        }
      });
      // The store checks the bytes itself before anything is registered, whatever fetched them.
      if (await sha256OfFile(target.partPath) != file.sha256.toLowerCase()) {
        await VerifiedDownload.deleteQuietly(target.partPath);
        await VerifiedDownload.deleteQuietly(target.sidecarPath);
        throw const DownloadFailure(DownloadFailureKind.checksumMismatch);
      }
      await File(target.partPath).rename(path);
      await VerifiedDownload.deleteQuietly(target.sidecarPath);
      before += file.bytes;
    }
  }

  Future<void> _slot(String id, bool priority) {
    if (_running < maxParallel) {
      _running++;
      return Future<void>.value();
    }
    final waiter = _Queued(id);
    if (priority) {
      _queue.insert(0, waiter);
    } else {
      _queue.add(waiter);
    }
    return waiter.ready.future;
  }

  void _promote(String id) {
    final i = _queue.indexWhere((q) => q.id == id);
    if (i > 0) _queue.insert(0, _queue.removeAt(i));
  }

  void _release() {
    if (_queue.isNotEmpty) {
      _queue.removeAt(0).ready.complete();
    } else {
      _running--;
    }
  }

  void _set(String id, ContentFontStatus status) {
    if (_status[id] == status) return;
    _status[id] = status;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

final class _Queued {
  _Queued(this.id);

  final String id;
  final Completer<void> ready = Completer<void>();
}

// =================================================================================================
// Wiring
// =================================================================================================

/// The app's content-font store (file header), or null without an editor runtime.
final contentFontStoreProvider = Provider<ContentFontStore?>((ref) {
  final runtime = ref.watch(editorRuntimeProvider);
  if (runtime == null) return null;
  final store = ContentFontStore(directory: runtime.roots.contentFontsDir);
  ref.onDispose(store.dispose);
  unawaited(store.initialize());
  return store;
}, name: 'contentFontStoreProvider');

/// The ids of the content-font families that render as themselves now (Figtree without a store).
final contentFontReadyIdsProvider = Provider<Set<String>>((ref) {
  final store = ref.watch(contentFontStoreProvider);
  if (store == null) return bundledContentFontIds;
  final ids = store.readyIds;
  void changed() {
    if (!setEquals(store.readyIds, ids)) ref.invalidateSelf();
  }

  store.addListener(changed);
  ref.onDispose(() => store.removeListener(changed));
  return ids;
}, name: 'contentFontReadyIdsProvider');

/// The ids of downloadable catalog families [project] uses (bundled and imported fonts excluded).
Set<String> projectDownloadFontIds(EditProject? project) {
  if (project == null) return const {};
  return _downloadIdsCache[project] ??= {
    for (final id in fontIdsOf(project))
      if (_downloadable.contains(id)) id,
  };
}

final Set<String> _downloadable = {
  for (final f in allContentFontFamilies)
    if (!f.isBundled) f.id,
};

final Expando<Set<String>> _downloadIdsCache = Expando<Set<String>>('downloadFontIds');

/// The downloadable catalog fonts the open project [id] uses; asks the store for them (at
/// priority) whenever the set changes, so they are ready by the time the text is drawn.
final projectContentFontsProvider = Provider.autoDispose.family<Set<String>, ProjectId>((ref, id) {
  final key = ref.watch(editorControllerProvider(id).select((s) => (projectDownloadFontIds(s.project).toList()..sort()).join(',')));
  if (key.isEmpty) return const {};
  final ids = key.split(',').toSet();
  final store = ref.watch(contentFontStoreProvider);
  if (store != null) scheduleMicrotask(() => unawaited(store.ensureAllReady(ids)));
  return ids;
}, name: 'projectContentFontsProvider');
