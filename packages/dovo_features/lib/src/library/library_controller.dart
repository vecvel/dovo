import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart' show EntryId, LibraryStore;
import 'package:path/path.dart' as p;

import '../controllers/providers.dart';
import '../player/resume_frames.dart';
import 'files/library_store_providers.dart' show libraryRevisionProvider, libraryStoreProvider;
import 'media_links.dart';
import 'thumbs/thumbnail_providers.dart' show thumbnailServiceProvider;

/// A history entry with its saved resume point.
@immutable
class LibraryRecentItem {
  const LibraryRecentItem({required this.media, this.resume});

  final MediaRef media;
  final ResumeInfo? resume;

  double get progress => resume?.progressWithFallback(media.duration) ?? 0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is LibraryRecentItem && media == other.media && resume == other.resume;

  @override
  int get hashCode => Object.hash(media, resume);
}

@immutable
class LibraryState {
  const LibraryState({
    this.recent = const [],
    this.videoPlaylists = const [],
    this.roots = const [],
    this.isLoading = false,
    this.hasLoaded = false,
    this.error,
    this.videoPlaylistRevision = 0,
  });

  final List<LibraryRecentItem> recent;
  final List<VideoPlaylistSummary> videoPlaylists;

  /// The user's linked folders.
  final List<LibraryFolder> roots;
  final bool isLoading;

  /// True once the first load finished; later refreshes keep showing the previous data.
  final bool hasLoaded;
  final String? error;

  /// Bumped whenever video playlist contents may have changed, so item lists recompute.
  final int videoPlaylistRevision;

  List<LibraryFolder> get userFolders => roots;

  LibraryState copyWith({
    List<LibraryRecentItem>? recent,
    List<VideoPlaylistSummary>? videoPlaylists,
    List<LibraryFolder>? roots,
    bool? isLoading,
    bool? hasLoaded,
    String? Function()? error,
    int? videoPlaylistRevision,
  }) {
    return LibraryState(
      recent: recent ?? this.recent,
      videoPlaylists: videoPlaylists ?? this.videoPlaylists,
      roots: roots ?? this.roots,
      isLoading: isLoading ?? this.isLoading,
      hasLoaded: hasLoaded ?? this.hasLoaded,
      error: error != null ? error() : this.error,
      videoPlaylistRevision: videoPlaylistRevision ?? this.videoPlaylistRevision,
    );
  }
}

/// Home/library state: continue-watching history, video playlists and library folders.
///
/// Deleted files (owner rule 2026-12-03): the history and the video playlists show only links whose
/// file is still there. A Dovo file in Recently deleted is hidden, not removed, so Restore brings
/// back its place, progress and resume frame; a file removed for good, or a file outside the library
/// that is gone, loses every link ([forgetMedia]). Every library write ticks
/// [libraryRevisionProvider], the one hook this listens to; `LibraryStore.purged` says which
/// entries went for good.
///
/// Video playlist mutations rethrow [VideoPlaylistException]; its message is safe to show to the user.
class LibraryController extends Notifier<LibraryState> {
  /// [frames] (LNK-01) are the resume frames of the Continue watching items: they go with their
  /// item (remove, clear, and items that dropped out of the history at the next refresh).
  LibraryController([this._overrideRepo, this._overrideSession, this._overrideFrames]);

  final LibraryRepository? _overrideRepo;
  final SessionRepository? _overrideSession;
  final ResumeFrameStore? _overrideFrames;

  late final LibraryRepository _repo = _overrideRepo ?? ref.watch(libraryRepositoryProvider);
  late final SessionRepository _session = _overrideSession ?? ref.watch(sessionRepositoryProvider);
  late final ResumeFrameStore? _frames = _overrideFrames ?? ref.watch(resumeFrameStoreProvider);
  int _refreshToken = 0;
  bool _launchSweepForgotten = false;

  /// The links of the history and the video playlists that are hidden (their files are in
  /// Recently deleted), so a library write that changes nothing shown changes no state.
  Set<String> _hidden = const {};

  LibraryStore? get _store => ref.read(libraryStoreProvider);

  @override
  LibraryState build() {
    ref.listen(libraryRevisionProvider, (_, __) => _libraryChanged());
    if (ref.read(libraryStoreProvider) case final store?) {
      final purged = store.purged.listen((ids) => unawaited(_forgetPurgedEntries(ids)));
      ref.onDispose(purged.cancel);
    }
    unawaited(Future.microtask(() {
      if (ref.mounted && _refreshToken == 0) return refresh();
    }));
    return const LibraryState(isLoading: true);
  }

  Future<void> refresh() async {
    final token = ++_refreshToken;
    state = state.copyWith(isLoading: true);
    try {
      if (!_launchSweepForgotten) {
        _launchSweepForgotten = true;
        final swept = _store?.openReport.sweep.entryIds ?? const <EntryId>[];
        if (swept.isNotEmpty) unawaited(_forgetPurgedEntries(swept));
      }
      unawaited(forgetMissingFiles(checkOutside: false));
      final recent = _loadRecent();
      final videoPlaylists = _videoPlaylistSummaries();
      final roots = await _repo.getLibraryRoots();
      if (!ref.mounted || token != _refreshToken) return;
      // LNK-01: frames of items no longer in Continue watching (e.g. past the history limit);
      // hidden items keep theirs for Restore.
      unawaited(_frames?.retainOnly([for (final media in _repo.getRecentlyPlayed()) media.pathOrUri]));
      _hidden = _hiddenLinks();
      state = state.copyWith(
        recent: recent,
        videoPlaylists: videoPlaylists,
        roots: roots,
        isLoading: false,
        hasLoaded: true,
        error: () => null,
        videoPlaylistRevision: state.videoPlaylistRevision + 1,
      );
    } catch (e) {
      debugPrint('[LibraryController] refresh failed: $e');
      if (!ref.mounted || token != _refreshToken) return;
      state = state.copyWith(
        isLoading: false,
        hasLoaded: true,
        error: () => "Couldn't load your library.",
      );
    }
  }

  ResumeInfo? resumeInfoFor(MediaRef media) {
    final key = canonicalMediaKey(media);
    if (key != media.id) {
      return _session.getResumeInfo(key) ?? _session.getResumeInfo(media.id);
    }
    return _session.getResumeInfo(media.id);
  }

  String? validateVideoPlaylistName(String name, {String? renaming}) =>
      _repo.validateVideoPlaylistName(name, renaming: renaming);

  bool hasVideoPlaylist(String name) => _repo.getSavedVideoPlaylistNames().contains(name);

  /// The shown items of video playlist [name], in order (files in Recently deleted are hidden).
  List<MediaRef> videoPlaylistItems(String name) {
    final store = _store;
    final items = _repo.getVideoPlaylist(name);
    if (store == null) return items;
    return [for (final media in items) if (_shown(store, media)) media];
  }

  static bool _shown(LibraryStore? store, MediaRef media) => mediaLinkState(store, media) == MediaLinkState.live;

  /// The stored index of the shown item [shownIndex] of video playlist [name], or -1.
  int _storedIndex(String name, int shownIndex) {
    final store = _store;
    if (store == null) return shownIndex;
    final items = _repo.getVideoPlaylist(name);
    var seen = -1;
    for (var i = 0; i < items.length; i++) {
      if (_shown(store, items[i]) && ++seen == shownIndex) return i;
    }
    return -1;
  }

  Future<void> _clearSessionResumeKeys(MediaRef media) async {
    final keys = <String>{
      canonicalMediaKey(media),
      if (media.id.isNotEmpty) media.id,
      if (media.pathOrUri.isNotEmpty) media.pathOrUri,
    };
    for (final key in keys) {
      await _session.clearResumePosition(key);
    }
  }

  /// Removes [media] from Home's Continue watching list. By default keeps saved per-video watch
  /// progress intact for Playlists and Library; pass [clearResume] true to wipe that too.
  Future<void> removeFromHistory(MediaRef media, {bool clearResume = false}) =>
      removeMultipleFromHistory([media], clearResume: clearResume);

  /// Removes all [items] from Home's Continue watching list cleanly in one batch write.
  Future<void> removeMultipleFromHistory(Iterable<MediaRef> items, {bool clearResume = false}) async {
    final list = items.toList();
    if (list.isEmpty) return;
    await _repo.removeMultipleFromHistory(list.map((m) => m.pathOrUri));
    if (clearResume) {
      for (final media in list) {
        await _clearSessionResumeKeys(media);
      }
    }
    await _frames?.removeAll([for (final media in list) media.pathOrUri]);
    _reloadRecent();
  }

  /// Clears Home's Continue watching list (items of files in Recently deleted stay for Restore). By
  /// default keeps saved per-video watch progress intact for Playlists and Library; pass
  /// [clearResume] true (e.g. Storage & history) to wipe both.
  Future<void> clearHistory({bool clearResume = false}) async {
    final store = _store;
    final cleared = [for (final media in _repo.getRecentlyPlayed()) if (_shown(store, media)) media];
    await _repo.removeMultipleFromHistory([for (final media in cleared) media.pathOrUri]);
    if (clearResume) {
      for (final media in cleared) {
        await _clearSessionResumeKeys(media);
      }
    }
    await _frames?.removeAll([for (final media in cleared) media.pathOrUri]);
    _reloadRecent();
  }

  /// Clears the saved watch progress / seek resume position of [media] across Playlists, Library,
  /// and Continue watching without deleting the file or removing it from history.
  Future<void> clearWatchProgress(MediaRef media) async {
    await _clearSessionResumeKeys(media);
    await _frames?.remove(media.pathOrUri);
    if (ref.mounted && ref.read(playerControllerProvider.exists)) {
      try {
        await ref.read(playerControllerProvider.notifier).clearLiveResume(media);
      } on Object {
        // Ignore when player controller is not ready or mocked out in unit tests.
      }
    }
    if (!ref.mounted) return;
    state = state.copyWith(
      recent: _loadRecent(),
      videoPlaylistRevision: state.videoPlaylistRevision + 1,
    );
  }

  Future<String> createVideoPlaylist(String name) async {
    final created = await _repo.createVideoPlaylist(name);
    _reloadVideoPlaylists();
    return created;
  }

  Future<String> renameVideoPlaylist(String oldName, String newName) async {
    final renamed = await _repo.renameVideoPlaylist(oldName, newName);
    _reloadVideoPlaylists();
    return renamed;
  }

  Future<void> deleteVideoPlaylist(String name) async {
    await _repo.deleteVideoPlaylist(name);
    _reloadVideoPlaylists();
  }

  /// Returns how many items were added (items already in the video playlist are skipped).
  Future<int> addToVideoPlaylist(String name, List<MediaRef> items) async {
    final added = await _repo.addToVideoPlaylist(name, items);
    _reloadVideoPlaylists();
    return added;
  }

  /// Removes the shown item at [index] (hidden items keep their place).
  Future<void> removeFromVideoPlaylist(String name, int index) async {
    await _repo.removeFromVideoPlaylist(name, _storedIndex(name, index));
    _reloadVideoPlaylists();
  }

  /// Moves the shown item at [from] so it ends up where the shown item [to] is.
  Future<void> moveVideoPlaylistItem(String name, int from, int to) async {
    await _repo.moveVideoPlaylistItem(name, _storedIndex(name, from), _storedIndex(name, to));
    _reloadVideoPlaylists();
  }

  /// Replaces [oldPathOrUri] with [replacement] across all saved Video Playlists without duplicating.
  Future<void> replaceInVideoPlaylists(String oldPathOrUri, MediaRef replacement) async {
    if (await _repo.replaceInVideoPlaylists(oldPathOrUri, replacement) > 0) {
      _reloadVideoPlaylists();
    }
  }

  Future<LibraryFolder> addFolder(String path) async {
    final folder = await _repo.addFolder(path);
    await _reloadRoots();
    return folder;
  }

  /// Removes the folder from the library only; nothing on disk changes.
  Future<void> removeFolder(String path) async {
    await _repo.removeFolder(path);
    await _reloadRoots();
  }

  /// Removes every link to the files at [pathOrUris] for good (they were deleted): their
  /// Continue watching items, watch progress and other per-file values, resume frames, video
  /// playlist items and the thumbnails of those links.
  Future<void> forgetMedia(Set<String> pathOrUris) async {
    if (pathOrUris.isEmpty) return;
    await _repo.removeMultipleFromHistory(pathOrUris);
    await _session.forgetMediaWhere(pathOrUris.contains);
    await _frames?.removeAll(pathOrUris);
    await _repo.removeFromVideoPlaylists(pathOrUris);
    if (ref.mounted) {
      final thumbs = ref.read(thumbnailServiceProvider);
      for (final path in pathOrUris) {
        await thumbs?.forgetItem('recent:$path');
        await thumbs?.forgetItem('playlist:$path');
      }
    }
    _reloadLists();
  }

  /// Forgets ([forgetMedia]) the links to Dovo files removed for good and, with [checkOutside], to
  /// files outside the library that no longer exist (one batched stat off the UI isolate). The app
  /// runs it once after start; library writes run it without the stat.
  Future<void> forgetMissingFiles({bool checkOutside = true}) async {
    final store = _store;
    final links = _allLinks();
    final gone = {
      for (final media in links)
        if (mediaLinkState(store, media) == MediaLinkState.purged) media.pathOrUri,
    };
    if (checkOutside) {
      final outside = {for (final media in links) if (isOutsideFile(media)) media.pathOrUri};
      if (outside.isNotEmpty) {
        gone.addAll(await ref.read(missingFilesProbeProvider)(outside.toList()));
        if (!ref.mounted) return;
      }
    }
    await forgetMedia(gone);
  }

  /// Forgets the links to the video files directly in linked folder [listing] that are no longer
  /// there (the folder was just read).
  Future<void> forgetMissingIn(DirectoryListing listing) async {
    if (listing.hasError) return;
    final listed = {for (final media in listing.media) media.pathOrUri};
    final folder = listing.path;
    await forgetMedia({
      for (final media in _allLinks())
        if (!media.isRemote &&
            LibraryRepository.isVideoPath(media.pathOrUri) &&
            p.equals(p.dirname(media.pathOrUri), folder) &&
            !listed.contains(media.pathOrUri))
          media.pathOrUri,
    });
  }

  /// Every stored link of the history and the video playlists, shown or not.
  List<MediaRef> _allLinks() => [
        ..._repo.getRecentlyPlayed(),
        for (final name in _repo.getSavedVideoPlaylistNames()) ..._repo.getVideoPlaylist(name),
      ];

  Set<String> _hiddenLinks() {
    final store = _store;
    if (store == null) return const {};
    return {for (final media in _allLinks()) if (!_shown(store, media)) media.pathOrUri};
  }

  /// Removes what is held for Dovo entries [ids] removed for good beyond their links: the
  /// per-file values of every path in them and their library thumbnails.
  Future<void> _forgetPurgedEntries(List<EntryId> ids) async {
    final gone = {for (final id in ids) id.value};
    await _session.forgetMediaWhere((mediaId) => gone.contains(libraryEntryIdOfPath(mediaId)?.value));
    if (!ref.mounted) return;
    final thumbs = ref.read(thumbnailServiceProvider);
    for (final id in gone) {
      await thumbs?.forgetItem(id);
    }
  }

  /// A library write: files may have gone to Recently deleted, come back, or gone for good.
  void _libraryChanged() {
    if (!ref.mounted || !state.hasLoaded) return;
    unawaited(forgetMissingFiles(checkOutside: false));
    final hidden = _hiddenLinks();
    if (setEquals(hidden, _hidden)) return;
    _reloadLists();
  }

  List<LibraryRecentItem> _loadRecent() {
    final store = _store;
    return [
      for (final media in _repo.getRecentlyPlayed())
        if (_shown(store, media)) LibraryRecentItem(media: media, resume: resumeInfoFor(media)),
    ];
  }

  List<VideoPlaylistSummary> _videoPlaylistSummaries() => [
        for (final name in _repo.getSavedVideoPlaylistNames())
          VideoPlaylistSummary(name: name, itemCount: videoPlaylistItems(name).length),
      ];

  void _reloadRecent() {
    if (ref.mounted) state = state.copyWith(recent: _loadRecent());
  }

  void _reloadVideoPlaylists() {
    if (!ref.mounted) return;
    state = state.copyWith(
      videoPlaylists: _videoPlaylistSummaries(),
      videoPlaylistRevision: state.videoPlaylistRevision + 1,
    );
  }

  void _reloadLists() {
    if (!ref.mounted) return;
    _hidden = _hiddenLinks();
    state = state.copyWith(
      recent: _loadRecent(),
      videoPlaylists: _videoPlaylistSummaries(),
      videoPlaylistRevision: state.videoPlaylistRevision + 1,
    );
  }

  Future<void> _reloadRoots() async {
    final roots = await _repo.getLibraryRoots();
    if (ref.mounted) state = state.copyWith(roots: roots);
  }
}
