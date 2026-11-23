// OWNER: AIS-45
//
// The speaker-model store (AIS plan D-70c, §7.3; ARCH v1.2 §7.5, V2-229, §400): the two ONNX files
// of a SpeakerModelSpec pack, downloaded under ONE v1.1 model consent through the AI-09 downloader
// (ModelDownloadTask: pinned huggingface.co URL, 302 with x-linked-size / x-linked-etag checked
// before any byte is written, resumable ranged GET on hf.co, SHA-256 in an isolate, header check,
// atomic rename, backup exclusion). The files sit with the speech models in
// `<support>/danaview/speech/models/`; this store keeps its own `speakers_manifest.json` there so
// the whisper store's manifest is untouched (the whisper store's "delete all" clears the folder,
// speaker files included, and its folder size counts them).
//
// Nothing here opens a connection before `download(consent)`, and the consent must equal
// `ConsentDisclosure.ofSpeakers(pack)` (no consent memory). A cancel with `keepPartial: false`
// leaves no file behind. Rule 30: nothing is logged.

library;

import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../catalog/speaker_model_catalog.dart';
import '../catalog/speech_model_catalog.dart';
import '../contracts/consent.dart';
import '../contracts/failures.dart';
import '../contracts/transcription_service.dart';
import 'model_downloader.dart';
import 'model_file_checks.dart';
import 'model_manifest.dart';
import 'model_store_ports.dart';

/// Installed speaker-model files, for `danaview_diarization` to load.
@immutable
final class SpeakerModelFiles {
  /// Creates the record.
  const SpeakerModelFiles({required this.pack, required this.segmentationPath, required this.embeddingPath});

  /// The pack (its clustering threshold and thread count go to the diarizer).
  final SpeakerModelSpec pack;

  /// Absolute path of the segmentation model.
  final String segmentationPath;

  /// Absolute path of the embedding model.
  final String embeddingPath;
}

/// The speaker-model store.
abstract interface class SpeakerModelStore {
  /// absent / downloading (also verifying) / ready / corrupt for the pack [packId].
  Future<SpeechModelStatus> statusOf(String packId);

  /// Paths of both files when the pack [packId] is ready, else null.
  Future<SpeakerModelFiles?> filesFor(String packId);

  /// Downloads the pack named by [consent]. One at a time: the same pack returns the running
  /// download, another pack throws [StateError]. A consent that does not equal
  /// `ConsentDisclosure.ofSpeakers(pack)` fails with `consentMismatch` before any request.
  ModelDownload download(UserConsent consent);

  /// The running download, if any.
  ModelDownload? get activeDownload;

  /// Deletes the pack [packId] (a file shared with another installed pack stays); throws
  /// [StateError] while a diarization job uses the models.
  Future<void> delete(String packId);

  /// Marks the pack [packId] damaged (a native load failed): deletes its files and reports
  /// [SpeechModelCorrupt] until it is downloaded again.
  Future<void> markCorrupt(String packId);

  /// Fires after every change (download finished or failed, delete, corrupt).
  Stream<void> watch();
}

/// File-backed [SpeakerModelStore].
final class FileSpeakerModelStore implements SpeakerModelStore, ModelDownloadHost {
  /// Creates a store under `<supportDirectory>/danaview/speech/models/`.
  ///
  /// [packs] and [config] default to the pinned catalog and production settings; tests pass small
  /// packs and a loopback server through them. [catalogPublished] defaults to
  /// [SpeakerModelCatalog.isPublished]: while the owner has not pinned the repository, a download
  /// that would use the catalog URLs fails with `server` before any request.
  FileSpeakerModelStore({
    required String supportDirectory,
    required ModelStorePlatform platform,
    DownloadWakelock wakelock = const NoDownloadWakelock(),
    bool Function()? isModelInUse,
    ModelDownloaderConfig config = const ModelDownloaderConfig(),
    List<SpeakerModelSpec>? packs,
    bool? catalogPublished,
    DateTime Function()? clock,
  })  : layout = ModelStoreLayout(supportDirectory),
        _platform = platform,
        _wakelock = wakelock,
        _isModelInUse = isModelInUse ?? (() => false),
        _config = config,
        _packs = packs ?? SpeakerModelCatalog.packs,
        _published = catalogPublished ?? SpeakerModelCatalog.isPublished,
        _clock = clock ?? DateTime.now;

  /// File layout (shared with the speech models).
  final ModelStoreLayout layout;

  final ModelStorePlatform _platform;
  final DownloadWakelock _wakelock;
  final bool Function() _isModelInUse;
  final ModelDownloaderConfig _config;
  final List<SpeakerModelSpec> _packs;
  final bool _published;
  final DateTime Function() _clock;

  final _Mutex _mutex = _Mutex();
  final Set<String> _corruptPacks = {};
  final StreamController<void> _changes = StreamController<void>.broadcast();
  ModelDownloadTask? _active;
  SpeakerModelSpec? _activePack;
  ModelDownloadProgress? _activeProgress;
  Future<void>? _prepared;

  /// `speakers_manifest.json` next to the speech models' manifest.
  String get manifestPath => p.join(layout.dir, 'speakers_manifest.json');

  // ------------------------------------------------------------------------------------------
  // Consent and download
  // ------------------------------------------------------------------------------------------

  @override
  ModelDownload? get activeDownload => _active;

  @override
  ModelDownload download(UserConsent consent) {
    final d = consent.disclosure;
    final pack = _lookup(d.modelId);
    // The consent must equal today's pack disclosure; nothing is requested otherwise.
    if (pack == null || d != ConsentDisclosure.ofSpeakers(pack)) {
      return FailedModelDownload(ModelDownloadFailureKind.consentMismatch);
    }
    if (!_published && _config.urlFor == null) {
      return FailedModelDownload(ModelDownloadFailureKind.server);
    }
    final running = _active;
    if (running != null) {
      if (_activePack?.id == pack.id) return running;
      throw StateError('Another speaker pack is downloading.');
    }
    // The downloader fetches `model` then `vad`: here the embedding, then the segmentation model.
    final task = ModelDownloadTask(
      model: pack.embedding,
      vad: pack.segmentation,
      totalBytes: pack.totalBytes,
      layout: layout,
      platform: _platform,
      wakelock: _wakelock,
      config: _config,
      host: this,
    );
    _active = task;
    _activePack = pack;
    _activeProgress = null;
    unawaited(task.done.then<void>((_) => _corruptPacks.remove(pack.id), onError: (Object _) {}).whenComplete(() {
      if (identical(_active, task)) {
        _active = null;
        _activePack = null;
        _activeProgress = null;
      }
      _notify();
    }));
    _notify();
    return task;
  }

  @override
  void reportProgress(String modelId, ModelDownloadProgress progress) {
    _activeProgress = progress;
  }

  @override
  void reportCorrupt(String modelId) {
    for (final pack in _packs) {
      if (pack.fileById(modelId) != null) _corruptPacks.add(pack.id);
    }
  }

  @override
  Future<InstalledSpeechModel?> installedOf(SpeechModelSpec spec) async {
    await _prepare();
    final entry = (await _loadManifest()).entryOf(spec.id);
    if (entry == null) return null;
    return await _checkEntry(spec, entry) ? _recordOf(spec, entry) : null;
  }

  @override
  Future<InstalledSpeechModel> commit(SpeechModelSpec spec) async {
    final to = layout.fileOf(spec);
    // Atomic: the final name only ever holds a verified file.
    await File(layout.partOf(spec)).rename(to);
    await _deleteQuietly(layout.sidecarOf(spec));
    await _platform.excludeFromBackup(to);
    final now = _clock().toUtc();
    final entry = ManifestEntry(
      id: spec.id,
      file: spec.fileName,
      sha256: spec.sha256.toLowerCase(),
      bytes: spec.bytes,
      installedAt: now,
      verifiedAt: now,
    );
    await _mutateManifest((m) => m.upsert(entry));
    return _recordOf(spec, entry);
  }

  // ------------------------------------------------------------------------------------------
  // Reading
  // ------------------------------------------------------------------------------------------

  @override
  Future<SpeechModelStatus> statusOf(String packId) async {
    final running = _active;
    if (running != null && _activePack?.id == packId) {
      return SpeechModelDownloading(_activeProgress ?? running.latest);
    }
    final pack = _lookup(packId);
    if (pack == null) return const SpeechModelMissing();
    await _prepare();
    if (_corruptPacks.contains(packId)) return const SpeechModelCorrupt();
    final manifest = await _loadManifest();
    InstalledSpeechModel? embedding;
    var missing = false;
    for (final file in pack.files) {
      final entry = manifest.entryOf(file.id);
      if (entry == null) {
        missing = true;
        continue;
      }
      if (!await _checkEntry(file, entry)) return const SpeechModelCorrupt();
      if (file.id == pack.embedding.id) embedding = _recordOf(file, entry);
    }
    if (missing || embedding == null) return const SpeechModelMissing();
    return SpeechModelReady(embedding);
  }

  @override
  Future<SpeakerModelFiles?> filesFor(String packId) async {
    final pack = _lookup(packId);
    if (pack == null) return null;
    if (await statusOf(packId) is! SpeechModelReady) return null;
    return SpeakerModelFiles(
      pack: pack,
      segmentationPath: layout.fileOf(pack.segmentation),
      embeddingPath: layout.fileOf(pack.embedding),
    );
  }

  @override
  Stream<void> watch() => _changes.stream;

  void _notify() {
    if (_changes.isClosed || !_changes.hasListener) return;
    _changes.add(null);
  }

  // ------------------------------------------------------------------------------------------
  // Writing
  // ------------------------------------------------------------------------------------------

  @override
  Future<void> delete(String packId) async {
    if (_isModelInUse()) throw StateError('In use by speaker detection');
    final pack = _lookup(packId);
    if (pack == null) return;
    await _cancelDownloadOf(packId);
    await _prepare();
    await _removePackFiles(pack);
    _corruptPacks.remove(packId);
    _notify();
  }

  @override
  Future<void> markCorrupt(String packId) async {
    final pack = _lookup(packId);
    if (pack == null) return;
    await _prepare();
    await _removePackFiles(pack);
    _corruptPacks.add(packId);
    _notify();
  }

  /// Installs [path] as the [spec] file of a pack without any network (CI and QA fixtures, the
  /// owner's staged copies). Verifies size, SHA-256 and the header; throws `ModelDownloadFailure`
  /// on a mismatch and [UnsupportedError] in release builds, where this seam does not exist.
  @visibleForTesting
  Future<InstalledSpeechModel> installFromFile(SpeechModelSpec spec, String path) async {
    if (const bool.fromEnvironment('dart.vm.product')) {
      throw UnsupportedError('installFromFile is available in debug and profile builds only.');
    }
    await _prepare();
    await Directory(layout.dir).create(recursive: true);
    final source = File(path);
    if (await source.length() != spec.bytes) throw const ModelDownloadFailure(ModelDownloadFailureKind.sizeMismatch);
    final part = layout.partOf(spec);
    await source.copy(part);
    if (await sha256OfFile(part) != spec.sha256.toLowerCase() || !await hasModelMagic(part, spec.format)) {
      await _deleteQuietly(part);
      throw const ModelDownloadFailure(ModelDownloadFailureKind.checksumMismatch);
    }
    final installed = await commit(spec);
    _notify();
    return installed;
  }

  // ------------------------------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------------------------------

  SpeakerModelSpec? _lookup(String id) {
    for (final pack in _packs) {
      if (pack.id == id) return pack;
    }
    return null;
  }

  Iterable<SpeechModelSpec> _allFiles() sync* {
    final seen = <String>{};
    for (final pack in _packs) {
      for (final f in pack.files) {
        if (seen.add(f.id)) yield f;
      }
    }
  }

  Future<void> _cancelDownloadOf(String packId) async {
    final running = _active;
    if (running == null || _activePack?.id != packId) return;
    running.cancel(keepPartial: false);
    try {
      await running.done;
    } on Object {
      // Cancelled on purpose.
    }
  }

  /// Removes the files of [pack] that no other installed pack of this store still needs.
  Future<void> _removePackFiles(SpeakerModelSpec pack) async {
    final manifest = await _loadManifest();
    final keep = <String>{};
    for (final other in _packs) {
      if (other.id == pack.id) continue;
      if (other.files.every((f) => manifest.entryOf(f.id) != null)) keep.addAll(other.files.map((f) => f.id));
    }
    for (final file in pack.files) {
      if (keep.contains(file.id)) continue;
      for (final path in [layout.fileOf(file), layout.partOf(file), layout.sidecarOf(file)]) {
        await _deleteQuietly(path);
      }
      await _mutateManifest((m) => m.without(file.id));
    }
  }

  InstalledSpeechModel _recordOf(SpeechModelSpec spec, ManifestEntry e) =>
      InstalledSpeechModel(spec: spec, installedAt: e.installedAt, lastUsedAt: e.lastUsedAt);

  /// Load-time integrity: the manifest hash is the catalog's, the size equals it and the header is
  /// right. No re-hash here; a full re-hash runs only when the manifest was lost ([_prepare]).
  Future<bool> _checkEntry(SpeechModelSpec spec, ManifestEntry e) async {
    if (e.sha256 != spec.sha256.toLowerCase() || e.bytes != spec.bytes) return false;
    final file = File(p.join(layout.dir, e.file));
    try {
      if (!await file.exists() || await file.length() != e.bytes) return false;
    } on FileSystemException {
      return false;
    }
    return hasModelMagic(file.path, spec.format);
  }

  Future<SpeechModelManifest> _loadManifest() async {
    try {
      final text = await File(manifestPath).readAsString();
      return SpeechModelManifest.tryDecode(text) ?? SpeechModelManifest.empty;
    } on FileSystemException {
      return SpeechModelManifest.empty;
    }
  }

  Future<void> _mutateManifest(SpeechModelManifest Function(SpeechModelManifest) change) => _mutex.run(() async {
        final next = change(await _loadManifest());
        await Directory(layout.dir).create(recursive: true);
        await writeStringAtomic(manifestPath, next.encode());
      });

  /// First-use housekeeping: create the folder (backup-excluded), sweep stale partials, and
  /// rebuild a lost manifest by hashing files whose size matches the catalog. Local only.
  Future<void> _prepare() => _prepared ??= _doPrepare();

  Future<void> _doPrepare() async {
    final dir = Directory(layout.dir);
    if (!await dir.exists()) await dir.create(recursive: true);
    await _platform.excludeFromBackup(layout.dir);

    final manifestFile = File(manifestPath);
    final lost = !await manifestFile.exists() || SpeechModelManifest.tryDecode(await manifestFile.readAsString()) == null;
    final now = _clock().toUtc();
    for (final spec in _allFiles()) {
      final part = File(layout.partOf(spec));
      if (await part.exists() && now.difference((await part.lastModified()).toUtc()) > _config.staleAfter) {
        await _deleteQuietly(part.path);
        await _deleteQuietly(layout.sidecarOf(spec));
      }
    }
    if (!lost) return;
    var manifest = SpeechModelManifest.empty;
    for (final spec in _allFiles()) {
      final file = File(layout.fileOf(spec));
      if (!await file.exists()) continue;
      if (await file.length() == spec.bytes &&
          await hasModelMagic(file.path, spec.format) &&
          await sha256OfFile(file.path) == spec.sha256.toLowerCase()) {
        manifest = manifest.upsert(ManifestEntry(
          id: spec.id,
          file: spec.fileName,
          sha256: spec.sha256.toLowerCase(),
          bytes: spec.bytes,
          installedAt: now,
          verifiedAt: now,
        ));
      } else {
        await _deleteQuietly(file.path);
      }
    }
    if (manifest.installed.isNotEmpty || await manifestFile.exists()) {
      await writeStringAtomic(manifestPath, manifest.encode());
    }
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Gone is gone.
    }
  }
}

/// Runs async sections one after another.
final class _Mutex {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() section) {
    final gate = Completer<void>();
    final previous = _tail;
    _tail = gate.future;
    return previous.then((_) => section()).whenComplete(gate.complete);
  }
}
