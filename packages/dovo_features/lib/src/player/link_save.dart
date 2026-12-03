// OWNER: LNK-02
//
// Save to Dovo for direct link videos (docs/v1.2/player/LINK_VIDEOS.md): which links can be
// saved, when the option is hidden (links that can't be saved, items already in Dovo, a save
// already running), and the flow: a HEAD request for the size, a question first on mobile data,
// a background download through [LinkDownloadPort] (the app root adapts the link downloads; null
// elsewhere, so nothing is offered), the import into Library root (`stagedCopy`, duplicates skipped),
// and afterwards the Continue watching item points at the saved file with its resume point and
// resume frame. Saves still running when the app was killed are imported on the next start.
//
// Nothing here logs; links, names and paths stay in the calls (rule 30).

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:crypto/crypto.dart' show sha256;
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../controllers/player_controller.dart' show PlayerController;
import '../controllers/providers.dart';
import '../library/files/library_store_providers.dart';
import '../library/import/import_providers.dart';
import '../library/library_providers.dart';
import 'dovo_player_actions.dart' show playerControlsReserve;
import 'resume_frames.dart' show resumeFrameStoreProvider;

// ---------------------------------------------------------------------------------------------
// Which links.
// ---------------------------------------------------------------------------------------------

/// The video extensions the library imports that a link may end in (no HLS: a later step).
const linkSaveVideoExtensions = <String>{
  'mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi', 'ts', 'mpg', 'mpeg', '3gp', 'wmv', 'flv', 'ogv',
  '3g2', 'm2ts', 'mts', 'vob', 'asf', 'mxf', 'wtv', 'dvr-ms', 'dv', 'rm', 'rmvb',
};

/// Whether [url] is a direct video link Dovo can save: http(s) (plain http only with
/// [allowInsecure]; iOS App Transport Security blocks it), a path ending in one of
/// [linkSaveVideoExtensions] (a query string is fine), no HTTP headers needed ([hasHeaders]) and
/// not a live stream ([isLive]). HLS, RTSP/RTMP and every other scheme are never saveable.
bool isSaveableLink(String url, {bool hasHeaders = false, bool isLive = false, bool allowInsecure = true}) {
  if (hasHeaders || isLive) return false;
  if (!allowInsecure && !isSecureLink(url)) return false;
  return linkFileName(url) != null;
}

/// Whether [url] is an https link.
bool isSecureLink(String url) => Uri.tryParse(url.trim())?.isScheme('https') ?? false;

/// Whether [media]'s length is known: a duration in the history entry, or the one saved with its
/// resume point. A link whose length was never known may be a live stream (IPTV and HTTP-FLV
/// links often end in `.ts` or `.flv`), so the Continue watching card does not offer to save it.
bool linkLengthKnown(MediaRef media, SessionRepository session) {
  if (media.duration > Duration.zero) return true;
  final resume = session.getResumeInfo(media.id);
  return resume != null && resume.duration > Duration.zero;
}

/// The file name a saveable [url] saves as (its last path segment, decoded), or null when [url]
/// is not a saveable link.
String? linkFileName(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https')) || uri.host.isEmpty) return null;
  final last = uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
  if (last == null) return null;
  final dot = last.lastIndexOf('.');
  if (dot <= 0 || dot == last.length - 1) return null;
  if (!linkSaveVideoExtensions.contains(last.substring(dot + 1).toLowerCase())) return null;
  final name = last.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
  return name.isEmpty || name.startsWith('.') ? null : name;
}

/// The download id of [url]: stable, so a retry of the same link continues from its resume data.
String linkSaveIdFor(String url) => 'lnk_${sha256.convert(utf8.encode(url)).toString().substring(0, 32)}';

// ---------------------------------------------------------------------------------------------
// The native port (the app root adapts dovo_library's downloads; rule D).
// ---------------------------------------------------------------------------------------------

/// What a HEAD request for a link said.
@immutable
final class LinkHeadInfo {
  /// A result; [statusCode] 0 means the server could not be reached.
  const LinkHeadInfo({required this.statusCode, this.sizeBytes, this.mimeType});

  /// The HTTP status (0: unreachable).
  final int statusCode;

  /// The size, or null when unknown.
  final int? sizeBytes;

  /// The content type, or null.
  final String? mimeType;
}

/// The current network path.
@immutable
final class LinkNetworkInfo {
  /// A path.
  const LinkNetworkInfo({this.reachable = true, this.expensive = false, this.constrained = false});

  /// Any path is up.
  final bool reachable;

  /// Mobile data (or a hotspot).
  final bool expensive;

  /// Low Data Mode.
  final bool constrained;
}

/// Why a download failed.
enum LinkSaveFailure {
  /// No connection or a dropped one.
  network,

  /// The server answered 4xx or 5xx.
  server,

  /// The file could not be written (a full disk).
  disk,

  /// iOS refused a plain http link.
  insecure,

  /// The link is not a video file (the server says so).
  notVideo,

  /// The download arrived but could not be added to the library.
  import,

  /// Anything else.
  unknown,
}

/// An event of one download.
@immutable
sealed class LinkSaveEvent {
  const LinkSaveEvent(this.id);

  /// The download.
  final String id;
}

/// Bytes arrived.
final class LinkSaveProgressEvent extends LinkSaveEvent {
  /// Progress of [id].
  const LinkSaveProgressEvent(super.id, this.receivedBytes, this.totalBytes);

  /// Bytes so far.
  final int receivedBytes;

  /// The expected size, or null.
  final int? totalBytes;
}

/// The file is complete at [path].
final class LinkSaveDoneEvent extends LinkSaveEvent {
  /// [id] finished.
  const LinkSaveDoneEvent(super.id, this.path);

  /// Where the file is.
  final String path;
}

/// The download failed.
final class LinkSaveFailedEvent extends LinkSaveEvent {
  /// [id] failed.
  const LinkSaveFailedEvent(super.id, this.failure, {this.statusCode});

  /// Why.
  final LinkSaveFailure failure;

  /// The HTTP status of a server failure.
  final int? statusCode;
}

/// The download was cancelled.
final class LinkSaveCancelledEvent extends LinkSaveEvent {
  /// [id] was cancelled.
  const LinkSaveCancelledEvent(super.id);
}

/// The native download side (dovo_library's downloads on iOS, adapted at the app root).
abstract interface class LinkDownloadPort {
  /// The app-owned directory downloads land in before the import.
  String get stagingDirectory;

  /// Whether plain http links can be downloaded (false on iOS: App Transport Security blocks them,
  /// so they are never offered).
  bool get allowsInsecureLinks;

  /// A HEAD request for [url]; never throws.
  Future<LinkHeadInfo> head(String url);

  /// The current network path; never throws.
  Future<LinkNetworkInfo> network();

  /// Starts download [id] of [url] into [destinationPath].
  Future<void> start({required String id, required String url, required String destinationPath});

  /// Cancels download [id].
  Future<void> cancel(String id);

  /// The ids of the downloads still running.
  Future<List<String>> active();

  /// Every download's events.
  Stream<LinkSaveEvent> get events;
}

/// The link-download port; the app root overrides it on iOS with the library open (null: no
/// link is offered for saving).
final linkDownloadPortProvider = Provider<LinkDownloadPort?>((ref) => null);

// ---------------------------------------------------------------------------------------------
// Already in Dovo.
// ---------------------------------------------------------------------------------------------

/// Whether [path] lies under the Dovo library root of [store].
bool isUnderLibraryRoot(LibraryStore store, String path) {
  String norm(String s) {
    var out = s.replaceAll(r'\', '/');
    if (out.startsWith('/private/var/')) out = out.substring('/private'.length);
    while (out.length > 1 && out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  final root = norm(store.paths.root);
  final p = norm(path);
  return p.length > root.length + 1 && p.startsWith('$root/');
}

/// Whether [media] already has a Dovo library entry: a local file under the library root, or a
/// link or file recorded as saved (a save, or the import's duplicate check) whose entry still
/// exists. A record whose entry was deleted is dropped.
bool mediaAlreadyInDovo(MediaRef media, {required LibraryRepository repo, required LibraryStore? store}) {
  if (store == null) return false;
  if (!media.isRemote && isUnderLibraryRoot(store, incomingLocalPath(media.pathOrUri) ?? media.pathOrUri)) return true;
  final recorded = repo.savedEntryIdFor(media.pathOrUri);
  if (recorded == null) return false;
  final id = EntryId.tryParse(recorded);
  final entry = id == null ? null : store.reader.entry(id);
  if (entry == null || entry.isTrashed) {
    unawaited(repo.forgetSavedEntry(media.pathOrUri));
    return false;
  }
  return true;
}

// ---------------------------------------------------------------------------------------------
// The controller.
// ---------------------------------------------------------------------------------------------

/// A save in flight.
@immutable
final class LinkSaveProgress {
  /// Progress of download [id].
  const LinkSaveProgress({required this.id, this.receivedBytes = 0, this.totalBytes});

  /// The download id.
  final String id;

  /// Bytes so far.
  final int receivedBytes;

  /// The expected size, or null.
  final int? totalBytes;

  /// 0–100, or null while the size is unknown.
  int? get percent {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    return (receivedBytes * 100 ~/ total).clamp(0, 100);
  }

  /// "Saving… 42 %" (or "Saving…" while the size is unknown).
  String get label => percent == null ? 'Saving…' : 'Saving… $percent %';

  @override
  bool operator ==(Object other) =>
      other is LinkSaveProgress && other.id == id && other.receivedBytes == receivedBytes && other.totalBytes == totalBytes;

  @override
  int get hashCode => Object.hash(id, receivedBytes, totalBytes);
}

/// What the menus offer for a media item.
sealed class LinkSaveAvailability {
  const LinkSaveAvailability();
}

/// Nothing (not saveable, already in Dovo, or no library or port).
final class LinkSaveHidden extends LinkSaveAvailability {
  /// Hidden.
  const LinkSaveHidden();
}

/// "Save to Dovo".
final class LinkSaveOffered extends LinkSaveAvailability {
  /// Offered.
  const LinkSaveOffered();
}

/// "Saving… N %" with Cancel.
final class LinkSaveRunning extends LinkSaveAvailability {
  /// Running with [progress].
  const LinkSaveRunning(this.progress);

  /// The save in flight.
  final LinkSaveProgress progress;
}

/// How a save ended.
enum LinkSaveResultKind {
  /// In the library ([LinkSaveResult.entry]).
  saved,

  /// Already in Dovo (the same link, or the same content).
  alreadySaved,

  /// The user said no to mobile data.
  declined,

  /// Cancelled.
  cancelled,

  /// Failed ([LinkSaveResult.failure]).
  failed,

  /// Nothing to do: no port, no library or not a saveable link.
  unavailable,
}

/// The result of [LinkSaveController.save].
@immutable
final class LinkSaveResult {
  /// A result.
  const LinkSaveResult(this.kind, {this.entry, this.failure, this.statusCode});

  /// How it ended.
  final LinkSaveResultKind kind;

  /// The library entry (saved or already saved).
  final FileEntry? entry;

  /// Why it failed.
  final LinkSaveFailure? failure;

  /// The HTTP status of a server failure.
  final int? statusCode;
}

/// Asks whether to save [sizeBytes] (null: unknown) on mobile data; true to go on.
typedef ConfirmMobileData = Future<bool> Function(int? sizeBytes);

/// Called once the download started (the progress toast).
typedef LinkSaveStarted = void Function(String url);

/// Runs link saves and knows which are in flight (state: link -> progress).
final class LinkSaveController extends Notifier<Map<String, LinkSaveProgress>> {
  LinkSaveController([this._overridePort, this._hasOverridePort = false]);

  final LinkDownloadPort? _overridePort;
  final bool _hasOverridePort;

  /// The native side.
  late final LinkDownloadPort? port =
      _hasOverridePort ? _overridePort : ref.watch(linkDownloadPortProvider);

  StreamSubscription<LinkSaveEvent>? _sub;
  final Map<String, Completer<LinkSaveEvent>> _waiting = {};
  final Map<String, String> _urlOfId = {};

  @override
  Map<String, LinkSaveProgress> build() {
    ref.onDispose(_disposeController);
    final p = port;
    if (p != null) {
      unawaited(_sub?.cancel());
      _sub = p.events.listen(_onEvent, onError: (Object _) {});
      unawaited(Future.microtask(_resumePending));
    }
    return const {};
  }

  LibraryRepository get _repo => ref.read(libraryRepositoryProvider);

  /// What a menu offers for [media]. [hasHeaders] and [isLive] come from the player when it knows.
  LinkSaveAvailability availability(MediaRef media, {bool hasHeaders = false, bool isLive = false}) {
    final p = port;
    if (p == null || !media.isRemote) return const LinkSaveHidden();
    final running = state[media.pathOrUri];
    if (running != null) return LinkSaveRunning(running);
    if (ref.read(importServiceProvider) == null) return const LinkSaveHidden();
    if (!isSaveableLink(media.pathOrUri, hasHeaders: hasHeaders, isLive: isLive, allowInsecure: p.allowsInsecureLinks)) {
      return const LinkSaveHidden();
    }
    if (mediaAlreadyInDovo(media, repo: _repo, store: ref.read(libraryStoreProvider))) return const LinkSaveHidden();
    return const LinkSaveOffered();
  }

  /// What the Continue watching card offers for [media]: like [availability], with a link whose
  /// length was never known ([linkLengthKnown]) treated as a possible live stream.
  LinkSaveAvailability cardAvailability(MediaRef media) {
    if (port == null || !media.isRemote) return const LinkSaveHidden();
    if (state.containsKey(media.pathOrUri)) return availability(media);
    final bool known;
    try {
      known = linkLengthKnown(media, ref.read(sessionRepositoryProvider));
    } on Object {
      return const LinkSaveHidden();
    }
    return availability(media, isLive: !known);
  }

  /// Saves [media] (a link) into Library root. [confirmMobileData] asks first on mobile data;
  /// [onStarted] runs once the download started.
  Future<LinkSaveResult> save(MediaRef media, {required ConfirmMobileData confirmMobileData, LinkSaveStarted? onStarted}) async {
    final p = port;
    final imports = ref.read(importServiceProvider);
    final url = media.pathOrUri;
    final name = linkFileName(url);
    if (p == null || imports == null || !media.isRemote || name == null) return const LinkSaveResult(LinkSaveResultKind.unavailable);
    if (!p.allowsInsecureLinks && !isSecureLink(url)) {
      return const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.insecure);
    }
    if (state.containsKey(url)) return const LinkSaveResult(LinkSaveResultKind.unavailable);
    if (mediaAlreadyInDovo(media, repo: _repo, store: ref.read(libraryStoreProvider))) {
      return LinkSaveResult(LinkSaveResultKind.alreadySaved, entry: _savedEntry(url));
    }

    final id = linkSaveIdFor(url);
    // Claim the link now, so a second tap while the HEAD request runs does nothing.
    state = {...state, url: LinkSaveProgress(id: id)};
    try {
      final head = await p.head(url);
      if (head.statusCode == 404 || head.statusCode == 410) {
        return LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.server, statusCode: head.statusCode);
      }
      final mime = head.mimeType?.toLowerCase();
      if (head.statusCode >= 200 && head.statusCode < 300 && mime != null && (mime.startsWith('text/') || mime.startsWith('image/'))) {
        return const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.notVideo);
      }
      final net = await p.network();
      if (!net.reachable) return const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.network);
      if (net.expensive || net.constrained) {
        if (!await confirmMobileData(head.sizeBytes)) return const LinkSaveResult(LinkSaveResultKind.declined);
      }
      if (!ref.mounted) return const LinkSaveResult(LinkSaveResultKind.cancelled);
      if (!state.containsKey(url)) return const LinkSaveResult(LinkSaveResultKind.cancelled);

      final dest = _destination(p, id, name);
      await _repo.setPendingLinkSave(id, {'url': url, 'title': media.title, 'dest': dest});
      _urlOfId[id] = url;
      final done = _waiting[id] = Completer<LinkSaveEvent>();
      state = {...state, url: LinkSaveProgress(id: id, totalBytes: head.sizeBytes)};
      try {
        await p.start(id: id, url: url, destinationPath: dest);
      } on Object {
        await _repo.setPendingLinkSave(id, null);
        return const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.unknown);
      }
      onStarted?.call(url);
      final event = await done.future;
      return switch (event) {
        LinkSaveDoneEvent(:final path) => await _importDownloaded(id, media, path, name),
        LinkSaveFailedEvent(:final failure, :final statusCode) => await _dropPending(
            id, dest, LinkSaveResult(LinkSaveResultKind.failed, failure: failure, statusCode: statusCode)),
        LinkSaveCancelledEvent() => await _dropPending(id, dest, const LinkSaveResult(LinkSaveResultKind.cancelled)),
        LinkSaveProgressEvent() => const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.unknown),
      };
    } finally {
      _waiting.remove(id);
      _urlOfId.remove(id);
      if (ref.mounted) state = {...state}..remove(url);
    }
  }

  /// Cancels the save of [url] (also while its HEAD request or question is still open).
  Future<void> cancel(String url) async {
    final progress = state[url];
    if (progress == null) return;
    final waiting = _waiting[progress.id];
    if (waiting == null) {
      // Not started yet: the flow sees the claim gone and stops.
      state = {...state}..remove(url);
      return;
    }
    try {
      await port?.cancel(progress.id);
    } on Object {
      // The native side reports the outcome; a failed call leaves the save running.
    }
  }

  void _disposeController() {
    unawaited(_sub?.cancel());
    for (final MapEntry(key: id, value: w) in _waiting.entries) {
      if (!w.isCompleted) w.complete(LinkSaveCancelledEvent(id));
    }
  }

  void _onEvent(LinkSaveEvent event) {
    final url = _urlOfId[event.id];
    if (event is LinkSaveProgressEvent) {
      if (url == null || !ref.mounted || !state.containsKey(url)) return;
      state = {
        ...state,
        url: LinkSaveProgress(id: event.id, receivedBytes: event.receivedBytes, totalBytes: event.totalBytes ?? state[url]!.totalBytes),
      };
      return;
    }
    final waiting = _waiting[event.id];
    if (waiting != null && !waiting.isCompleted) waiting.complete(event);
  }

  String _destination(LinkDownloadPort p, String id, String name) {
    final dir = p.stagingDirectory.endsWith('/') ? p.stagingDirectory.substring(0, p.stagingDirectory.length - 1) : p.stagingDirectory;
    final dot = name.lastIndexOf('.');
    return '$dir/$id${name.substring(dot)}';
  }

  Future<LinkSaveResult> _dropPending(String id, String dest, LinkSaveResult result) async {
    await _repo.setPendingLinkSave(id, null);
    await _deleteQuietly(dest);
    return result;
  }

  FileEntry? _savedEntry(String pathOrUri) {
    final recorded = _repo.savedEntryIdFor(pathOrUri);
    final id = recorded == null ? null : EntryId.tryParse(recorded);
    return id == null ? null : ref.read(libraryStoreProvider)?.reader.entry(id);
  }

  /// Imports the finished download at [path] for [media] and points Continue watching at it.
  Future<LinkSaveResult> _importDownloaded(String id, MediaRef media, String path, String name) async {
    final imports = ref.read(importServiceProvider);
    if (imports == null) return _dropPending(id, path, const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.import));
    ImportItem item;
    try {
      item = await imports.result(imports.enqueue(
        ImportSource.file(path, displayName: name, sourceHint: SourceHint.player, stagedCopy: true),
        duplicates: DuplicatePolicy.skip,
      ));
    } on Object {
      return _dropPending(id, path, const LinkSaveResult(LinkSaveResultKind.failed, failure: LinkSaveFailure.import));
    }
    await _repo.setPendingLinkSave(id, null);
    await _deleteQuietly(path);
    final entry = item.entry ?? item.duplicateOf;
    final kind = switch (item.state) {
      ImportItemState.done => LinkSaveResultKind.saved,
      ImportItemState.skipped => LinkSaveResultKind.alreadySaved,
      ImportItemState.cancelled => LinkSaveResultKind.cancelled,
      _ => LinkSaveResultKind.failed,
    };
    if (entry == null || (kind != LinkSaveResultKind.saved && kind != LinkSaveResultKind.alreadySaved)) {
      return LinkSaveResult(kind == LinkSaveResultKind.cancelled ? kind : LinkSaveResultKind.failed,
          failure: kind == LinkSaveResultKind.cancelled ? null : LinkSaveFailure.import);
    }
    await _repo.rememberSavedEntry(media.pathOrUri, entry.id.value);
    await _repointContinueWatching(media, entry);
    return LinkSaveResult(kind, entry: entry);
  }

  /// Points the Continue watching item of [link] at the Dovo copy [entry], with the resume point
  /// (and the other per-file values) and the resume frame moved to it.
  Future<void> _repointContinueWatching(MediaRef link, FileEntry entry) async {
    final store = ref.read(libraryStoreProvider);
    if (store == null) return;
    final saved = LibraryRepository.mediaRefForFile(store.paths.entryFile(entry.id, entry.displayName));
    final session = ref.read(sessionRepositoryProvider);
    PlayerController? player;
    var playing = false;
    try {
      final controller = ref.read(playerControllerProvider.notifier);
      player = controller;
      playing = ref.read(playerControllerProvider).currentMediaRef?.pathOrUri == link.pathOrUri;
      // The latest position of a link still playing goes with it.
      if (playing) controller.saveResumePoint();
    } on Object {
      // No player (tests, or the engine is not ready): the stored point moves as it is.
      player = null;
    }
    await repointContinueWatchingItem(
      from: link,
      to: saved,
      library: _repo,
      session: session,
      moveResumeFrame: ref.read(resumeFrameStoreProvider)?.move,
    );
    await _repo.replaceInVideoPlaylists(link.pathOrUri, saved);
    // A link still playing (or opened again later) now stores its resume point, per-file values,
    // history duration and frame under the saved copy, so Continue watching keeps following it.
    if (player != null && player.ref.mounted) {
      player.adoptSavedCopy(link, saved);
      if (playing) {
        // A periodic save that landed under the link during the move goes along too; then the
        // current position is written under the copy.
        await session.moveMediaValues(link.id, saved.id);
        if (player.ref.mounted) player.saveResumePoint();
      }
    }
    try {
      unawaited(ref.read(libraryControllerProvider.notifier).refresh());
    } on Object {
      // No library controller yet: the Home reads the history when it opens.
    }
  }

  /// Picks up the saves of an earlier run: running ones are followed, finished ones imported,
  /// the rest dropped.
  Future<void> _resumePending() async {
    final p = port;
    if (p == null) return;
    final Map<String, Map<String, String>> pending;
    try {
      pending = _repo.pendingLinkSaves();
    } on Object {
      return;
    }
    if (pending.isEmpty) return;
    List<String> active;
    try {
      active = await p.active();
    } on Object {
      active = const [];
    }
    for (final MapEntry(key: id, value: record) in pending.entries) {
      final url = record['url'];
      final dest = record['dest'];
      final name = url == null ? null : linkFileName(url);
      if (!ref.mounted) return;
      if (url == null || dest == null || name == null) {
        await _repo.setPendingLinkSave(id, null);
        continue;
      }
      final media = MediaUrl.tryParse(url)?.copyWith(title: record['title']) ??
          MediaRef(id: url, title: record['title'] ?? name, pathOrUri: url, isRemote: true);
      if (active.contains(id)) {
        unawaited(_follow(id, media, dest, name));
      } else if (File(dest).existsSync()) {
        unawaited(_importDownloaded(id, media, dest, name));
      } else {
        await _repo.setPendingLinkSave(id, null);
      }
    }
  }

  Future<void> _follow(String id, MediaRef media, String dest, String name) async {
    final url = media.pathOrUri;
    _urlOfId[id] = url;
    final done = _waiting[id] = Completer<LinkSaveEvent>();
    state = {...state, url: LinkSaveProgress(id: id)};
    try {
      final event = await done.future;
      if (event is LinkSaveDoneEvent) {
        await _importDownloaded(id, media, event.path, name);
      } else {
        await _dropPending(id, dest, const LinkSaveResult(LinkSaveResultKind.cancelled));
      }
    } finally {
      _waiting.remove(id);
      _urlOfId.remove(id);
      if (ref.mounted) state = {...state}..remove(url);
    }
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } on Object {
      // Already gone.
    }
  }
}

/// Moves the Continue watching item [from] to [to] in place: the history entry, the per-file
/// values of the resume point ([SessionRepository.moveMediaValues]) and, through
/// [moveResumeFrame] (LNK-01's `ResumeFrameStore.move`), the resume frame. Returns false when
/// [from] is not in Continue watching (nothing else moves then, except the resume values and frame
/// of a link that is still known).
Future<bool> repointContinueWatchingItem({
  required MediaRef from,
  required MediaRef to,
  required LibraryRepository library,
  required SessionRepository session,
  Future<bool> Function(String from, String to)? moveResumeFrame,
}) async {
  final listed = await library.replaceInHistory(from.pathOrUri, to);
  await session.moveMediaValues(from.id, to.id);
  if (moveResumeFrame != null) {
    try {
      await moveResumeFrame(from.pathOrUri, to.pathOrUri);
    } on Object {
      // No frame to move.
    }
  }
  return listed;
}

/// The link saves; reads [linkDownloadPortProvider].
final linkSaveControllerProvider = NotifierProvider<LinkSaveController, Map<String, LinkSaveProgress>>(
  LinkSaveController.new,
);

// ---------------------------------------------------------------------------------------------
// The UI flow and the menu entries.
// ---------------------------------------------------------------------------------------------

/// "About 42 MB" for [bytes], or null when unknown.
String? approximateSize(int? bytes) {
  if (bytes == null || bytes <= 0) return null;
  const mb = 1000 * 1000;
  if (bytes >= 1000 * mb) {
    final gb = bytes / (1000 * mb);
    return 'About ${gb.toStringAsFixed(gb >= 10 ? 0 : 1)} GB';
  }
  return 'About ${(bytes / mb).ceil()} MB';
}

/// The toast text for a finished save, or null when there is nothing to say (declined).
(String, DovoToastKind)? linkSaveMessage(LinkSaveResult result) => switch (result.kind) {
      LinkSaveResultKind.saved => ('Saved to Dovo', DovoToastKind.success),
      LinkSaveResultKind.alreadySaved => ('Already in Dovo', DovoToastKind.info),
      LinkSaveResultKind.cancelled => ('Saving cancelled', DovoToastKind.info),
      LinkSaveResultKind.declined || LinkSaveResultKind.unavailable => null,
      LinkSaveResultKind.failed => (
          switch (result.failure) {
            LinkSaveFailure.network => "Couldn't save this video. Check your connection and try again.",
            LinkSaveFailure.server => result.statusCode == null
                ? "Couldn't save this video. The server didn't send it."
                : "Couldn't save this video. The server didn't send it (error ${result.statusCode}).",
            LinkSaveFailure.disk => "There isn't enough space on this device to save this video.",
            LinkSaveFailure.insecure => 'iOS saves only links that start with https.',
            LinkSaveFailure.notVideo => "This link doesn't lead to a video file.",
            LinkSaveFailure.import => "Couldn't add this video to your Dovo folders.",
            LinkSaveFailure.unknown || null => "Couldn't save this video.",
          },
          DovoToastKind.error
        ),
    };

/// Runs the save of [media] with its dialogs and toasts. [inPlayer] places the toasts above the
/// player's controls. Returns the result.
Future<LinkSaveResult> saveLinkToDovo(BuildContext context, WidgetRef ref, MediaRef media, {bool inPlayer = false}) async {
  final controller = ref.read(linkSaveControllerProvider.notifier);
  // Toasts outlive the screen that started the save (the player may close meanwhile).
  final root = Navigator.maybeOf(context, rootNavigator: true)?.context ?? context;
  final live = ValueNotifier<String>('Saving…');
  void toast(String message, DovoToastKind kind, {String? action, VoidCallback? onAction, ValueListenable<String>? listenable, Duration? duration}) {
    final onScreen = context.mounted;
    final target = onScreen ? context : (root.mounted ? root : null);
    if (target == null) return;
    DovoToast.show(
      target,
      message,
      kind: kind,
      actionLabel: action,
      onAction: onAction,
      messageListenable: listenable,
      duration: duration ?? const Duration(milliseconds: 2400),
      bottomOffset: inPlayer && onScreen ? playerControlsReserve(context) : 24,
    );
  }

  void onProgress() {
    final progress = ref.read(linkSaveControllerProvider)[media.pathOrUri];
    if (progress != null) live.value = progress.label;
  }

  final sub = ref.listenManual<Map<String, LinkSaveProgress>>(
    linkSaveControllerProvider,
    (_, __) => onProgress(),
  );
  try {
    final result = await controller.save(
      media,
      confirmMobileData: (bytes) async {
        if (!context.mounted) return false;
        return showDovoConfirm(
          context,
          title: 'Save on mobile data?',
          message: approximateSize(bytes) ?? "The video's size isn't known.",
          confirmLabel: 'Save',
          icon: DovoIcons.download,
        );
      },
      onStarted: (_) {
        onProgress();
        toast(live.value, DovoToastKind.info,
            action: 'Cancel',
            onAction: () => unawaited(controller.cancel(media.pathOrUri)),
            listenable: live,
            duration: const Duration(hours: 12));
      },
    );
    DovoToast.dismiss();
    if (linkSaveMessage(result) case (final message, final kind)) toast(message, kind);
    return result;
  } finally {
    sub.close();
    live.dispose();
  }
}

/// The Continue watching card's ⋯ entries for a link: "Save to Dovo", or "Saving… N %" with
/// "Cancel saving"; none when the option is hidden.
/// Links whose length was never known (possible live streams) are not offered.
List<DovoMenuEntry> linkSaveMenuEntries(
  BuildContext context,
  WidgetRef ref,
  MediaRef media, {
  bool requireKnownLength = true,
}) {
  final controller = ref.read(linkSaveControllerProvider.notifier);
  final availability = requireKnownLength ? controller.cardAvailability(media) : controller.availability(media);
  return switch (availability) {
    LinkSaveHidden() => const [],
    LinkSaveOffered() => [
        DovoMenuItem(
          label: 'Save to Dovo',
          icon: DovoIcons.download,
          onTap: () => unawaited(saveLinkToDovo(context, ref, media)),
        ),
      ],
    LinkSaveRunning(:final progress) => [
        DovoMenuItem(label: progress.label, icon: DovoIcons.download, enabled: false),
        DovoMenuItem(
          label: 'Cancel saving',
          icon: DovoIcons.close,
          onTap: () => unawaited(ref.read(linkSaveControllerProvider.notifier).cancel(media.pathOrUri)),
        ),
      ],
  };
}

/// What the player's ⋯ sheet offers for the playing link (watches its save, so the sheet follows
/// the progress). "Save to Dovo" shows only once the link plays or is paused with a known length:
/// while it loads it may still turn out to be a live stream.
LinkSaveAvailability playerLinkSaveAvailability(WidgetRef ref) {
  final item = ref.watch(queueControllerProvider).currentItem;
  if (item == null || !item.isRemote) return const LinkSaveHidden();
  ref.watch(linkSaveControllerProvider.select((saves) => saves[item.pathOrUri]));
  final player = ref.watch(playerControllerProvider);
  final loaded = player.currentMediaRef?.pathOrUri == item.pathOrUri &&
      (player.status == PlaybackStatus.playing || player.status == PlaybackStatus.paused);
  final isLive = !loaded || player.duration <= Duration.zero;
  return ref.read(linkSaveControllerProvider.notifier).availability(
        item,
        hasHeaders: player.currentSource?.httpHeaders?.isNotEmpty ?? false,
        isLive: isLive,
      );
}

/// The player ⋯ sheet's rows for the playing link: "Save to Dovo", or "Saving… N %" with Cancel.
/// [actionRef] and [toastContext] belong to the player (they outlive the sheet); [closeThen]
/// closes the sheet first.
List<Widget> playerLinkSaveTiles(
  WidgetRef ref, {
  required WidgetRef actionRef,
  required BuildContext toastContext,
  required void Function(VoidCallback action) closeThen,
}) {
  final item = ref.read(queueControllerProvider).currentItem;
  return switch (playerLinkSaveAvailability(ref)) {
    LinkSaveHidden() => const [],
    LinkSaveOffered() when item != null => [
        DovoListTile(
          key: const ValueKey('player-sheet-save-link'),
          leading: const DovoIconTile(DovoIcons.download),
          title: 'Save to Dovo',
          subtitle: 'Download this video into your Dovo folders',
          onTap: () => closeThen(() => unawaited(saveLinkToDovo(toastContext, actionRef, item, inPlayer: true))),
        ),
      ],
    LinkSaveOffered() => const [],
    LinkSaveRunning(:final progress) => [
        DovoListTile(
          key: const ValueKey('player-sheet-saving-link'),
          leading: const DovoIconTile(DovoIcons.download),
          title: progress.label,
          subtitle: 'Saving into your Dovo folders',
          semanticLabel: '${progress.label}. Saving into your Dovo folders',
          trailing: DovoButton.text(
            key: const ValueKey('player-sheet-cancel-save-link'),
            label: 'Cancel',
            onPressed: item == null ? null : () => unawaited(ref.read(linkSaveControllerProvider.notifier).cancel(item.pathOrUri)),
          ),
        ),
      ],
  };
}
