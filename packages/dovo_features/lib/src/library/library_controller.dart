import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';

import '../controllers/providers.dart';
import '../player/resume_frames.dart';

/// A history entry with its saved resume point and whether its file is still reachable.
@immutable
class LibraryRecentItem {
  const LibraryRecentItem({required this.media, this.resume, this.exists = true});

  final MediaRef media;
  final ResumeInfo? resume;

  /// False when a local file has been moved or deleted; remote links are always true.
  final bool exists;

  double get progress => resume?.progressWithFallback(media.duration) ?? 0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LibraryRecentItem && media == other.media && resume == other.resume && exists == other.exists;

  @override
  int get hashCode => Object.hash(media, resume, exists);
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

  @override
  LibraryState build() {
    unawaited(Future.microtask(() {
      if (ref.mounted && _refreshToken == 0) return refresh();
    }));
    return const LibraryState(isLoading: true);
  }

  Future<void> refresh() async {
    final token = ++_refreshToken;
    state = state.copyWith(isLoading: true);
    try {
      final recent = _loadRecent();
      final videoPlaylists = _repo.getVideoPlaylistSummaries();
      final roots = await _repo.getLibraryRoots();
      if (!ref.mounted || token != _refreshToken) return;
      // LNK-01: frames of items no longer in Continue watching (e.g. past the history limit).
      unawaited(_frames?.retainOnly([for (final item in recent) item.media.pathOrUri]));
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

  List<MediaRef> videoPlaylistItems(String name) => _repo.getVideoPlaylist(name);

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

  /// Clears Home's Continue watching list. By default keeps saved per-video watch progress intact
  /// for Playlists and Library; pass [clearResume] true (e.g. Storage & history) to wipe both.
  Future<void> clearHistory({bool clearResume = false}) async {
    final cleared = _repo.getRecentlyPlayed();
    await _repo.clearHistory();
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

  Future<void> removeFromVideoPlaylist(String name, int index) async {
    await _repo.removeFromVideoPlaylist(name, index);
    _reloadVideoPlaylists();
  }

  /// Moves the item at [from] so it ends up at index [to].
  Future<void> moveVideoPlaylistItem(String name, int from, int to) async {
    await _repo.moveVideoPlaylistItem(name, from, to);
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

  List<LibraryRecentItem> _loadRecent() => [
        for (final media in _repo.getRecentlyPlayed())
          LibraryRecentItem(
            media: media,
            resume: resumeInfoFor(media),
            exists: LibraryRepository.mediaExists(media),
          ),
      ];

  void _reloadRecent() {
    if (ref.mounted) state = state.copyWith(recent: _loadRecent());
  }

  void _reloadVideoPlaylists() {
    if (!ref.mounted) return;
    state = state.copyWith(
      videoPlaylists: _repo.getVideoPlaylistSummaries(),
      videoPlaylistRevision: state.videoPlaylistRevision + 1,
    );
  }

  Future<void> _reloadRoots() async {
    final roots = await _repo.getLibraryRoots();
    if (ref.mounted) state = state.copyWith(roots: roots);
  }
}
