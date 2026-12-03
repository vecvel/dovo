import 'dart:convert';
import 'dart:io';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../scanner/natural_sort.dart';
import '../storage/library_storage.dart';

/// Thrown by video playlist mutations; [message] is safe to show to the user.
class VideoPlaylistException implements Exception {
  final String message;

  const VideoPlaylistException(this.message);

  @override
  String toString() => message;
}

/// Library state (folders, video playlists, history) stored as rows that point at paths.
/// Nothing here writes to, moves, or deletes user media (§7.0).
class LibraryRepository {
  final SharedPreferences _prefs;
  final LibraryStorage _storage;

  LibraryRepository(this._prefs, {LibraryStorage? storage}) : _storage = storage ?? LibraryStorage();

  /// Storage backing on-device file imports and path rebasing.
  LibraryStorage get storage => _storage;

  /// See [LibraryStorage.resolveStoredPath].
  String resolveStoredPath(String path) => _storage.resolveStoredPath(path);

  static Future<LibraryRepository> create() async {
    final prefs = await SharedPreferences.getInstance();
    return LibraryRepository(prefs);
  }

  static const _kVideoPlaylists = 'saved_video_playlists';
  static const _kVideoPlaylistPrefix = 'video_playlist_';
  static const _kHistory = 'recent_history';
  static const _kFolders = 'library_folders';
  static const _historyLimit = 50;
  static const _maxVideoPlaylistNameLength = 100;
  static const _countedSubfolderLimit = 64;

  static const Set<String> videoExtensions = {
    '.mkv', '.mp4', '.m4v', '.mov', '.avi', '.webm', '.ts', '.m2ts', '.mts',
    '.flv', '.wmv', '.ogv', '.3gp', '.mpg', '.mpeg', '.iso',
    '.3g2', '.m2t', '.vob', '.asf', '.mxf', '.wtv', '.dvr-ms', '.dv', '.rm', '.rmvb', '.bik', '.bk2', '.smk',
    '.h264', '.264', '.avc', '.h265', '.hevc', '.265', '.vvc', '.266', '.ivf', '.obu', '.y4m', '.m2v', '.mpv',
    '.vc1', '.rcv', '.h263', '.263',
  };

  static const _systemEntryNames = {
    r'$recycle.bin', 'system volume information', 'lost+found', '@eadir', '#recycle', '#snapshot', '__macosx',
  };

  static bool isVideoPath(String path) => videoExtensions.contains(p.extension(path).toLowerCase());

  /// A local [MediaRef] for [path] with episode numbers parsed from the file name.
  static MediaRef mediaRefForFile(String path) {
    final name = p.basename(path);
    final episode = EpisodeParser.parse(name);
    return MediaRef(
      id: path,
      title: name,
      pathOrUri: path,
      seasonNumber: episode.season,
      episodeNumber: episode.episode,
    );
  }

  /// The file a disc copied into [folder] opens through, or null when [folder] holds no disc: the
  /// Blu-ray `BDMV/index.bdmv` or the DVD `VIDEO_TS/VIDEO_TS.IFO` of a disc root, or the
  /// `index.bdmv` / `VIDEO_TS.IFO` of a `BDMV` / `VIDEO_TS` folder itself. Names are matched in
  /// upper and lower case, as copies keep either.
  static String? discEntryPath(String folder) {
    String? existing(List<String> parts) {
      for (final spelled in [parts, [for (final s in parts) s.toLowerCase()]]) {
        final path = p.joinAll([folder, ...spelled]);
        if (File(path).existsSync()) return path;
      }
      return null;
    }

    final name = p.basename(folder).toUpperCase();
    if (name == 'BDMV') return existing(['index.bdmv']);
    if (name == 'VIDEO_TS') return existing(['VIDEO_TS.IFO']);
    return existing(['BDMV', 'index.bdmv']) ?? existing(['VIDEO_TS', 'VIDEO_TS.IFO']);
  }

  /// A [MediaRef] for the disc in [folder] (see [discEntryPath]), titled with the folder's name
  /// (the disc root's when [folder] is its BDMV / VIDEO_TS folder); null when there is none.
  static MediaRef? mediaRefForDisc(String folder) {
    final entry = discEntryPath(folder);
    if (entry == null) return null;
    final name = p.basename(folder);
    final title = const {'BDMV', 'VIDEO_TS'}.contains(name.toUpperCase()) ? p.basename(p.dirname(folder)) : name;
    return MediaRef(id: entry, title: title, pathOrUri: entry);
  }

  /// False only for local media whose file no longer exists; remote media is always true.
  static bool mediaExists(MediaRef media) => media.isRemote || File(media.pathOrUri).existsSync();

  // Library folders

  /// User-added library roots, in the order they were added. Excludes the device folder.
  List<LibraryFolder> getFolders() {
    final folders = <LibraryFolder>[];
    for (final raw in _readStringList(_kFolders)) {
      final folder = _decodeFolder(raw);
      if (folder != null && !folders.any((f) => p.equals(f.path, folder.path))) folders.add(folder);
    }
    return folders;
  }

  /// Adds a library root (the path is normalized; an existing root is returned as-is).
  /// Throws [ArgumentError] for an empty path. Never touches the disk.
  Future<LibraryFolder> addFolder(String path, {String? label}) async {
    final normalized = _normalizeFolderPath(path);
    if (normalized.isEmpty) throw ArgumentError.value(path, 'path', 'must not be empty');
    final folders = getFolders();
    for (final folder in folders) {
      if (p.equals(folder.path, normalized)) return folder;
    }
    final trimmedLabel = label?.trim() ?? '';
    final folder = LibraryFolder(
      path: normalized,
      label: trimmedLabel.isNotEmpty ? trimmedLabel : _defaultLabel(normalized),
      addedAt: DateTime.fromMillisecondsSinceEpoch(DateTime.now().millisecondsSinceEpoch),
    );
    await _writeFolders([...folders, folder]);
    return folder;
  }

  /// Removes a library root from the app only; the folder and its files stay on disk.
  Future<void> removeFolder(String path) async {
    final normalized = _normalizeFolderPath(path);
    final folders = getFolders();
    final kept = folders.where((f) => !p.equals(f.path, normalized)).toList();
    if (kept.length != folders.length) await _writeFolders(kept);
  }

  /// User-added library roots, in the order they were added.
  Future<List<LibraryFolder>> getLibraryRoots() async => getFolders();

  /// One level of [path]: naturally sorted subfolders and video files, hidden/system
  /// entries skipped. Never throws; unreadable folders return a listing with [DirectoryListing.error].
  static Future<DirectoryListing> browseDirectory(String path) async {
    final name = _defaultLabel(path);
    final dir = Directory(path);
    try {
      if (!await dir.exists()) {
        return DirectoryListing(
          path: path,
          name: name,
          error: "This folder isn't available. It may have been moved, renamed, or be on a drive that isn't connected.",
        );
      }

      final folderPaths = <String>[];
      final files = <String>[];
      final discs = <MediaRef>[];
      await for (final entity in dir.list(followLinks: true)) {
        final entryName = p.basename(entity.path);
        if (_isHiddenOrSystem(entryName)) continue;
        if (entity is Directory) {
          // A disc copied into a folder plays as one video rather than opening as a folder.
          final disc = mediaRefForDisc(entity.path);
          if (disc != null) {
            discs.add(disc);
          } else {
            folderPaths.add(entity.path);
          }
        } else if (entity is File && isVideoPath(entity.path)) {
          files.add(entity.path);
        }
      }

      folderPaths.sort((a, b) => NaturalSortComparator.compare(p.basename(a), p.basename(b)));
      files.sort((a, b) => NaturalSortComparator.compare(p.basename(a), p.basename(b)));

      final countSubfolders = folderPaths.length <= _countedSubfolderLimit;
      final folders = await Future.wait(folderPaths.map((folderPath) async => LibraryFolderEntry(
            name: p.basename(folderPath),
            path: folderPath,
            mediaCount: countSubfolders ? await _countMedia(folderPath) : null,
          )));

      return DirectoryListing(
        path: path,
        name: name,
        folders: folders,
        media: [
          ...discs..sort((a, b) => NaturalSortComparator.compare(a.title, b.title)),
          ...files.map(mediaRefForFile),
        ],
      );
    } on FileSystemException catch (e) {
      final code = e.osError?.errorCode;
      final denied = code == 1 || code == 5 || code == 13;
      return DirectoryListing(
        path: path,
        name: name,
        error: denied
            ? "Dovo doesn't have permission to read this folder. Add it again to grant access."
            : "Couldn't read this folder.",
      );
    } catch (_) {
      return DirectoryListing(path: path, name: name, error: "Couldn't read this folder.");
    }
  }

  /// Video files directly inside [directoryPath], naturally sorted.
  static Future<List<MediaRef>> scanDirectory(String directoryPath) async =>
      (await browseDirectory(directoryPath)).media;

  // Video playlists

  List<String> getSavedVideoPlaylistNames() {
    final names = <String>[];
    for (final name in _readStringList(_kVideoPlaylists)) {
      if (name.trim().isNotEmpty && !names.contains(name)) names.add(name);
    }
    return names;
  }

  /// Null when [name] can be used for a new video playlist (or for renaming [renaming]); otherwise
  /// a user-facing reason. Names are trimmed and compared case-insensitively.
  String? validateVideoPlaylistName(String name, {String? renaming}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return 'Enter a Video Playlist name.';
    if (trimmed.length > _maxVideoPlaylistNameLength) return 'Use $_maxVideoPlaylistNameLength characters or fewer.';
    final lower = trimmed.toLowerCase();
    final taken = getSavedVideoPlaylistNames().any((n) => n != renaming && n.toLowerCase() == lower);
    // The verdict comes first so a long name can't push it out of view.
    return taken ? 'That name is already used by another Video Playlist.' : null;
  }

  /// Creates an empty video playlist and returns its stored (trimmed) name.
  /// Throws [VideoPlaylistException] when the name is empty, too long, or already used.
  Future<String> createVideoPlaylist(String name) async {
    final error = validateVideoPlaylistName(name);
    if (error != null) throw VideoPlaylistException(error);
    final trimmed = name.trim();
    await _prefs.setStringList(_kVideoPlaylists, [...getSavedVideoPlaylistNames(), trimmed]);
    await _prefs.setStringList('$_kVideoPlaylistPrefix$trimmed', const []);
    return trimmed;
  }

  /// Renames a video playlist in place (keeping its position and items) and returns the new name.
  /// Throws [VideoPlaylistException] when [oldName] doesn't exist or [newName] is invalid.
  Future<String> renameVideoPlaylist(String oldName, String newName) async {
    final names = getSavedVideoPlaylistNames();
    final index = names.indexOf(oldName);
    if (index < 0) throw const VideoPlaylistException('This Video Playlist no longer exists.');
    final error = validateVideoPlaylistName(newName, renaming: oldName);
    if (error != null) throw VideoPlaylistException(error);
    final trimmed = newName.trim();
    if (trimmed == oldName) return oldName;

    final items = _readStringList('$_kVideoPlaylistPrefix$oldName');
    await _prefs.setStringList('$_kVideoPlaylistPrefix$trimmed', items);
    names[index] = trimmed;
    await _prefs.setStringList(_kVideoPlaylists, names);
    await _prefs.remove('$_kVideoPlaylistPrefix$oldName');
    return trimmed;
  }

  /// Replaces the items of [name], creating the video playlist if needed.
  Future<void> saveVideoPlaylist(String name, List<MediaRef> items) async {
    final names = getSavedVideoPlaylistNames();
    if (!names.contains(name)) {
      await _prefs.setStringList(_kVideoPlaylists, [...names, name]);
    }
    await _prefs.setStringList('$_kVideoPlaylistPrefix$name', items.map(_encodeRef).toList());
  }

  /// Items of [name] in order; corrupted entries are skipped.
  List<MediaRef> getVideoPlaylist(String name) => _decodeRefs(_readStringList('$_kVideoPlaylistPrefix$name'));

  /// Appends [items] not already in the video playlist (matched by `pathOrUri`) and returns how many
  /// were added. Throws [VideoPlaylistException] when the video playlist doesn't exist.
  Future<int> addToVideoPlaylist(String name, List<MediaRef> items) async {
    _requireVideoPlaylist(name);
    final current = getVideoPlaylist(name);
    final seen = current.map((m) => m.pathOrUri).toSet();
    final added = items.where((m) => seen.add(m.pathOrUri)).toList();
    if (added.isNotEmpty) await saveVideoPlaylist(name, [...current, ...added]);
    return added.length;
  }

  /// Removes the item at [index]; out-of-range indexes are ignored.
  Future<void> removeFromVideoPlaylist(String name, int index) async {
    final items = getVideoPlaylist(name);
    if (index < 0 || index >= items.length) return;
    items.removeAt(index);
    await saveVideoPlaylist(name, items);
  }

  /// Moves the item at [from] so it ends up at index [to]; out-of-range indexes are ignored.
  Future<void> moveVideoPlaylistItem(String name, int from, int to) async {
    final items = getVideoPlaylist(name);
    if (from < 0 || from >= items.length || to < 0 || to >= items.length || from == to) return;
    items.insert(to, items.removeAt(from));
    await saveVideoPlaylist(name, items);
  }

  /// Replaces every playlist entry matching [oldPathOrUri] with [replacement] (dropping
  /// duplicates if [replacement] is already present in that playlist). Returns how many playlists changed.
  Future<int> replaceInVideoPlaylists(String oldPathOrUri, MediaRef replacement) async {
    if (oldPathOrUri == replacement.pathOrUri) return 0;
    var updatedCount = 0;
    for (final name in getSavedVideoPlaylistNames()) {
      final items = getVideoPlaylist(name);
      if (!items.any((m) => m.pathOrUri == oldPathOrUri)) continue;
      final seen = <String>{};
      final next = <MediaRef>[];
      for (final item in items) {
        final mapped = item.pathOrUri == oldPathOrUri
            ? (item.duration == Duration.zero ? replacement : replacement.copyWith(duration: item.duration))
            : item;
        if (seen.add(mapped.pathOrUri)) next.add(mapped);
      }
      await saveVideoPlaylist(name, next);
      updatedCount++;
    }
    return updatedCount;
  }

  /// Takes every item whose `pathOrUri` is in [pathOrUris] out of every video playlist (their
  /// files were deleted). Returns how many playlists changed.
  Future<int> removeFromVideoPlaylists(Set<String> pathOrUris) async {
    if (pathOrUris.isEmpty) return 0;
    var changed = 0;
    for (final name in getSavedVideoPlaylistNames()) {
      final items = getVideoPlaylist(name);
      final kept = [for (final m in items) if (!pathOrUris.contains(m.pathOrUri)) m];
      if (kept.length == items.length) continue;
      await saveVideoPlaylist(name, kept);
      changed++;
    }
    return changed;
  }

  /// Deletes the video playlist only; its media files are untouched.
  Future<void> deleteVideoPlaylist(String name) async {
    final names = getSavedVideoPlaylistNames()..remove(name);
    await _prefs.setStringList(_kVideoPlaylists, names);
    await _prefs.remove('$_kVideoPlaylistPrefix$name');
  }

  // History

  /// Most recent first, at most 50 entries.
  List<MediaRef> getRecentlyPlayed() => _decodeRefs(_readStringList(_kHistory));

  /// Moves [media] to the top of history. A zero duration keeps the previously known duration.
  Future<void> recordPlayed(MediaRef media) async {
    final recents = getRecentlyPlayed();
    final previous = recents.where((r) => r.pathOrUri == media.pathOrUri).firstOrNull;
    recents.removeWhere((r) => r.pathOrUri == media.pathOrUri);
    final keepDuration = media.duration == Duration.zero && previous != null;
    recents.insert(0, keepDuration ? media.copyWith(duration: previous.duration) : media);
    await _writeHistory(recents.take(_historyLimit).toList());
  }

  /// Updates the stored duration of a history entry without reordering it.
  Future<void> updateHistoryDuration(String pathOrUri, Duration duration) async {
    if (duration <= Duration.zero) return;
    final recents = getRecentlyPlayed();
    final index = recents.indexWhere((r) => r.pathOrUri == pathOrUri);
    if (index < 0 || recents[index].duration == duration) return;
    recents[index] = recents[index].copyWith(duration: duration);
    await _writeHistory(recents);
  }

  Future<void> removeFromHistory(String pathOrUri) => removeMultipleFromHistory([pathOrUri]);

  /// Removes all matching [pathOrUris] from watch history in a single write.
  Future<void> removeMultipleFromHistory(Iterable<String> pathOrUris) async {
    final targets = pathOrUris.toSet();
    if (targets.isEmpty) return;
    final recents = getRecentlyPlayed();
    final before = recents.length;
    recents.removeWhere((r) => targets.contains(r.pathOrUri));
    if (recents.length != before) await _writeHistory(recents);
  }

  /// Points the history entry of [oldPathOrUri] at [replacement] in the same place (LNK-02: a
  /// saved link now plays its Dovo copy). A zero duration keeps the known one; an entry already
  /// listed for [replacement] is dropped so it appears once. Returns false when [oldPathOrUri]
  /// is not in history.
  Future<bool> replaceInHistory(String oldPathOrUri, MediaRef replacement) async {
    final recents = getRecentlyPlayed();
    final index = recents.indexWhere((r) => r.pathOrUri == oldPathOrUri);
    if (index < 0) return false;
    final previous = recents[index];
    final next = replacement.duration == Duration.zero ? replacement.copyWith(duration: previous.duration) : replacement;
    final updated = <MediaRef>[
      for (var i = 0; i < recents.length; i++)
        if (i == index) next else if (recents[i].pathOrUri != replacement.pathOrUri) recents[i],
    ];
    await _writeHistory(updated);
    return true;
  }

  // Saved into Dovo (LNK-02): which links and local files already have a Dovo library entry.

  static const _kSavedMedia = 'dovo_saved_media';
  static const _savedMediaLimit = 500;

  /// The decoded records, read once and replaced on every write (the menus ask on each build).
  Map<String, String>? _savedMediaCache;

  /// The Dovo library entry id recorded for [pathOrUri] (a saved link, or a local file whose
  /// content the import found in the library), or null.
  String? savedEntryIdFor(String pathOrUri) => (_savedMediaCache ??= _decodeSavedMedia())[pathOrUri];

  /// Records that [pathOrUri] is in the Dovo library as entry [entryId] (newest kept first; at
  /// most 500 records).
  Future<void> rememberSavedEntry(String pathOrUri, String entryId) async {
    final records = _readSavedMedia()..remove(pathOrUri);
    final next = Map<String, String>.fromEntries(<String, String>{pathOrUri: entryId, ...records}.entries.take(_savedMediaLimit));
    _savedMediaCache = next;
    await _prefs.setString(_kSavedMedia, jsonEncode(next));
  }

  /// Drops the record of [pathOrUri] (its entry was deleted).
  Future<void> forgetSavedEntry(String pathOrUri) async {
    final records = _readSavedMedia();
    if (records.remove(pathOrUri) == null) return;
    _savedMediaCache = records;
    await _prefs.setString(_kSavedMedia, jsonEncode(records));
  }

  /// A copy of the records (callers may change it).
  Map<String, String> _readSavedMedia() => {...(_savedMediaCache ??= _decodeSavedMedia())};

  Map<String, String> _decodeSavedMedia() {
    final raw = _prefs.getString(_kSavedMedia);
    if (raw == null) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      return {
        for (final e in decoded.entries)
          if (e.key is String && e.value is String) e.key as String: e.value as String,
      };
    } catch (_) {
      return <String, String>{};
    }
  }

  // Link saves in flight (LNK-02), so a relaunched app can import a download that finished while
  // it was not running.

  static const _kPendingLinkSaves = 'dovo_pending_link_saves';

  /// Download id -> its record (`url`, `title`, `dest`) of every link save not finished yet.
  Map<String, Map<String, String>> pendingLinkSaves() {
    final raw = _prefs.getString(_kPendingLinkSaves);
    if (raw == null) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.key is String && e.value is Map)
            e.key as String: {
              for (final f in (e.value as Map).entries)
                if (f.key is String && f.value is String) f.key as String: f.value as String,
            },
      };
    } catch (_) {
      return {};
    }
  }

  /// Records (or, with [record] null, drops) the pending link save [id].
  Future<void> setPendingLinkSave(String id, Map<String, String>? record) async {
    final all = pendingLinkSaves();
    if (record == null) {
      if (all.remove(id) == null) return;
    } else {
      all[id] = record;
    }
    if (all.isEmpty) {
      await _prefs.remove(_kPendingLinkSaves);
    } else {
      await _prefs.setString(_kPendingLinkSaves, jsonEncode(all));
    }
  }

  // Sidecar subtitle discovery (Read-only §7.3)
  static Future<List<String>> discoverSidecarSubtitles(String mediaPath) async {
    final file = File(mediaPath);
    if (!await file.exists()) return const [];

    final dir = file.parent;
    final baseName = p.basenameWithoutExtension(mediaPath).toLowerCase();
    const validExts = {'.srt', '.ass', '.ssa', '.vtt', '.sub'};
    final found = <String>{};
    final results = <String>[];
    final visitedDirs = <String>{};

    // file.srt, file.en.srt, ... next to the video or in a Subs/Subtitles folder.
    for (final dirPath in [dir.path, for (final name in ['Subs', 'subs', 'Subtitles', 'subtitles']) p.join(dir.path, name)]) {
      try {
        final candidate = Directory(dirPath);
        if (!await candidate.exists()) continue;
        // 'Subs' and 'subs' are the same folder on case-insensitive filesystems.
        if (!visitedDirs.add(await candidate.resolveSymbolicLinks())) continue;
        await for (final entity in candidate.list()) {
          if (entity is! File) continue;
          if (!validExts.contains(p.extension(entity.path).toLowerCase())) continue;
          if (!p.basenameWithoutExtension(entity.path).toLowerCase().startsWith(baseName)) continue;
          final canonical = await entity.resolveSymbolicLinks();
          if (found.add(canonical)) results.add(entity.path);
        }
      } catch (_) {}
    }
    return results;
  }

  // Storage helpers

  void _requireVideoPlaylist(String name) {
    if (!getSavedVideoPlaylistNames().contains(name)) {
      throw const VideoPlaylistException('This Video Playlist no longer exists.');
    }
  }

  List<String> _readStringList(String key) {
    try {
      return List.of(_prefs.getStringList(key) ?? const <String>[]);
    } catch (_) {
      return <String>[];
    }
  }

  Future<void> _writeHistory(List<MediaRef> items) =>
      _prefs.setStringList(_kHistory, items.map(_encodeRef).toList());

  Future<void> _writeFolders(List<LibraryFolder> folders) => _prefs.setStringList(
        _kFolders,
        folders
            .map((f) => jsonEncode({
                  'path': f.path,
                  'label': f.label,
                  'addedAt': f.addedAt?.millisecondsSinceEpoch,
                }))
            .toList(),
      );

  LibraryFolder? _decodeFolder(String raw) {
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final path = map['path'];
      if (path is! String || path.trim().isEmpty) return null;
      final label = map['label'];
      final addedAt = map['addedAt'];
      return LibraryFolder(
        path: path,
        label: label is String && label.isNotEmpty ? label : _defaultLabel(path),
        addedAt: addedAt is int ? DateTime.fromMillisecondsSinceEpoch(addedAt) : null,
      );
    } catch (_) {
      return null;
    }
  }

  static String _encodeRef(MediaRef m) => jsonEncode({
        'id': m.id,
        'title': m.title,
        'pathOrUri': m.pathOrUri,
        'durationMs': m.duration.inMilliseconds,
        'isRemote': m.isRemote,
        'season': m.seasonNumber,
        'episode': m.episodeNumber,
      });

  List<MediaRef> _decodeRefs(List<String> raw) => [
        for (final item in raw)
          if (_decodeRef(item) case final ref?) ref,
      ];

  MediaRef? _decodeRef(String raw) {
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final pathOrUri = map['pathOrUri'];
      if (pathOrUri is! String || pathOrUri.isEmpty) return null;
      final isRemote = map['isRemote'] == true;
      final id = map['id'];
      final title = map['title'];
      final durationMs = map['durationMs'];
      final season = map['season'];
      final episode = map['episode'];
      final resolved = isRemote ? pathOrUri : _storage.resolveStoredPath(pathOrUri);
      return MediaRef(
        // Local ids are the path, so they move with the container too.
        id: id is String && id.isNotEmpty && id != pathOrUri ? id : resolved,
        title: title is String && title.isNotEmpty ? title : p.basename(pathOrUri),
        pathOrUri: resolved,
        isRemote: isRemote,
        duration: Duration(milliseconds: durationMs is num ? durationMs.toInt() : 0),
        seasonNumber: season is int ? season : 0,
        episodeNumber: episode is int ? episode : 0,
      );
    } catch (_) {
      return null;
    }
  }

  static String _normalizeFolderPath(String path) {
    final trimmed = path.trim();
    return trimmed.isEmpty ? '' : p.normalize(trimmed);
  }

  static String _defaultLabel(String path) {
    final name = p.basename(p.normalize(path));
    return name.isEmpty || name == p.separator ? path : name;
  }

  static bool _isHiddenOrSystem(String name) =>
      name.startsWith('.') || _systemEntryNames.contains(name.toLowerCase());

  static Future<int?> _countMedia(String path) async {
    try {
      var count = 0;
      await for (final entity in Directory(path).list(followLinks: true)) {
        if (_isHiddenOrSystem(p.basename(entity.path))) continue;
        if ((entity is File && isVideoPath(entity.path)) || (entity is Directory && discEntryPath(entity.path) != null)) count++;
      }
      return count;
    } catch (_) {
      return null;
    }
  }
}
