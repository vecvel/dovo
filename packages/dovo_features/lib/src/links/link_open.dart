// OWNER: §3B Open any link (docs/v1.2/player/ENGINE_TODO.md)
//
// Opens a link in Dovo's own viewer for its kind, the same way from Open link (and its Paste),
// the share sheet and `dovo://` links:
//
// * [resolveLink] tells the kind from the content (link_resolver.dart);
// * videos, audio and every stream go to the player exactly as before (the caller's `play`);
// * a photo is fetched whole into the link cache and shown in the photo viewer, a document is
//   fetched the same way and shown by the app's document viewer ([linkDocumentOpenerProvider]);
//   both offer Save to Dovo (a copy imported into the library) and the cache file goes when the
//   viewer closes;
// * a slow check or a download shows a progress dialog with Cancel; a link nothing opens, and a
//   failed download, say why.
//
// Nothing here logs a link, a name or a path (rule 30).

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/dovo_data.dart' show LibraryRepository, LibraryStorage;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:material_ui/material_ui.dart';

import '../archives/zip_inspector.dart';
import '../archives/zip_sheet.dart';
import '../library/filters/entry_widgets.dart' show formatFileSize;
import '../library/import/import_providers.dart';
import '../library/photo_viewer/photo_viewer_entry.dart' show photoMimeTypeOf;
import '../library/photo_viewer/photo_viewer_screen.dart';
import '../library/photos/photo_grid_item.dart';
import 'background_downloads.dart';
import 'link_fetch.dart';
import 'link_resolver.dart';

/// Reads a provider (a [WidgetRef]'s or a [ProviderContainer]'s `read`).
typedef LinkReader = T Function<T>(ProviderListenable<T> provider);

/// The probe links are resolved with; tests override it.
final linkProbeProvider = Provider<LinkProbe>((ref) => const HttpLinkProbe());

/// A linked photo or document fetched for its viewer.
@immutable
final class LinkFile {
  /// The file at [path], shown as [name], fetched from [url].
  const LinkFile({required this.path, required this.name, required this.url, this.mimeType, this.docKind, this.sizeBytes});

  /// The local file (in the link cache, or the file of a `file://` link).
  final String path;

  /// The name shown and saved.
  final String name;

  /// The link.
  final String url;

  /// The MIME type, when known.
  final String? mimeType;

  /// The Documents sub-filter of a document.
  final DocumentKind? docKind;

  /// The size in bytes.
  final int? sizeBytes;

  // Never prints the name, the link or the path (rule 30).
  @override
  String toString() => 'LinkFile(${docKind?.name ?? mimeType ?? '?'})';
}

/// Shows a fetched link document full screen; [saveAction] (null: none) goes into the viewer's top
/// bar. Completes when the viewer closes.
typedef LinkDocumentOpener = Future<void> Function(BuildContext context, LinkReader read, LinkFile file, {Widget? saveAction});

/// The document viewer for link documents; the app root sets it (null: documents can't open).
final linkDocumentOpenerProvider = Provider<LinkDocumentOpener?>((ref) => null);

/// How long a check or download runs before its progress dialog shows (quick links show none).
const Duration linkProgressDelay = Duration(milliseconds: 300);

/// The text of a link whose download failed.
String linkDownloadFailedMessage(int? statusCode) =>
    statusCode == null ? "Couldn't download this file. Check your connection and try again." : "Couldn't download this file (error $statusCode).";

/// The target of an incoming value: the link a `dovo://open?url=…` or `dovo://https://…` link
/// wraps, else [raw] itself (trimmed).
String unwrapDovoLink(String raw) {
  final s = raw.trim();
  if (!s.startsWith('dovo://')) return s;
  final query = Uri.tryParse(s)?.queryParameters['url'];
  if (query != null && query.isNotEmpty) return query;
  final stripped = s.substring('dovo://'.length);
  return stripped.startsWith('http://') || stripped.startsWith('https://') || stripped.startsWith('/') ? stripped : s;
}

/// The remote link an incoming value opens (a link, or a `dovo://` link wrapping one); null for a
/// file, a `file://` link or anything that is not a link.
MediaRef? incomingLinkOf(String raw) {
  final link = MediaUrl.tryParseLink(unwrapDovoLink(raw));
  return link != null && link.isRemote ? link : null;
}

/// Opens [link] (a ref from [MediaUrl.tryParseLink]) in the viewer for its kind. Videos, audio
/// and streams go to [play] (as the 1.1 link path did).
///
/// When [targetVideoPlaylist] is non-null, verifies that the link resolves to a playable video or a
/// video-containing ZIP archive instead of opening photos, documents, or non-video archives.
Future<void> openAnyLink(
  BuildContext context,
  LinkReader read,
  MediaRef link, {
  required void Function(MediaRef media) play,
  String? targetVideoPlaylist,
}) async {
  if (!link.isRemote) {
    return _openLocal(
      context,
      read,
      link,
      play: play,
      targetVideoPlaylist: targetVideoPlaylist,
    );
  }
  final uri = Uri.tryParse(link.pathOrUri);
  if (uri == null) return;
  final rootNav = Navigator.of(context, rootNavigator: true);
  final progress = _LinkProgress(context)..start();
  try {
    final resolution = await progress.guard(resolveLink(uri, probe: read(linkProbeProvider)));
    if (resolution == null || !context.mounted) return;
    switch (resolution.kind) {
      case LinkKind.video:
        progress.close();
        play(link);
      case LinkKind.audio:
        progress.close();
        if (targetVideoPlaylist != null) {
          if (context.mounted) {
            await _showNotPlayableForPlaylist(
              context,
              message: 'This link is audio only. A Video Playlist only plays videos and streams.',
            );
          }
          return;
        }
        play(link);
      case LinkKind.unknown:
        progress.close();
        if (context.mounted && await _showProblem(context, resolution, playlistMode: targetVideoPlaylist != null)) {
          play(link);
        }
      case LinkKind.image || LinkKind.document:
        final resolvedUri = resolution.finalUri ?? uri;
        final lowerName = (resolution.fileName ?? '').toLowerCase();
        final isZipArchive = resolution.kind == LinkKind.document &&
            (resolution.mimeType == 'application/zip' ||
                lowerName.endsWith('.zip') ||
                lowerName.endsWith('.cbz'));
        if (targetVideoPlaylist != null && !isZipArchive) {
          progress.close();
          if (context.mounted) {
            await _showNotPlayableForPlaylist(
              context,
              message: resolution.kind == LinkKind.image
                  ? 'This link is a photo. Video Playlists only play videos and streams, not photos or documents.'
                  : 'This link is a document. Video Playlists only play videos and streams, not photos or documents.',
            );
          }
          return;
        }
        if (isZipArchive) {
          final name = resolution.fileName ?? 'Archive.zip';
          progress.checkingArchive(name);
          final remoteSource = HttpRangeZipByteSource(resolvedUri);
          var handedToSheet = false;
          progress.onCancel = () => unawaited(remoteSource.close());
          try {
            final inspection = await progress.guard(
              ZipInspector.inspect(remoteSource, archiveName: name),
            );
            if (!context.mounted) return;
            if (inspection != null) {
              if (targetVideoPlaylist != null && !inspection.hasVideos) {
                progress.close();
                if (context.mounted) {
                  await _showNotPlayableForPlaylist(
                    context,
                    message: "This archive doesn't contain any playable videos. Video Playlists only play videos, not documents or photos.",
                  );
                }
                return;
              }
              if (inspection.entries.isNotEmpty) {
                handedToSheet = true;
                progress.close();
                await openArchiveInspector(
                  context,
                  remoteUri: resolvedUri,
                  archiveName: name,
                  targetVideoPlaylist: targetVideoPlaylist,
                  initialSource: remoteSource,
                  initialInspection: inspection,
                  onDownloadRemoteArchive: () {
                    final downloadCtx = rootNav.mounted ? rootNav.context : context;
                    if (!downloadCtx.mounted) return;
                    final dlProgress = _LinkProgress(downloadCtx)..start();
                    unawaited(_downloadAndOpenLinkFile(
                      downloadCtx,
                      rootNav,
                      read,
                      dlProgress,
                      link: link,
                      uri: resolvedUri,
                      resolution: resolution,
                      targetVideoPlaylist: targetVideoPlaylist,
                    ));
                  },
                );
                return;
              }
            }
          } catch (_) {
            // Range unsupported, CDN altered bytes, redirect issue, or non-standard ZIP:
            // fall straight into downloading in the exact same dialog cleanly.
          } finally {
            progress.onCancel = null;
            if (!handedToSheet) {
              await remoteSource.close();
            }
          }
          if (progress.isCancelled || !context.mounted) return;
        }
        await _downloadAndOpenLinkFile(
          context,
          rootNav,
          read,
          progress,
          link: link,
          uri: resolvedUri,
          resolution: resolution,
          targetVideoPlaylist: targetVideoPlaylist,
        );
    }
  } finally {
    progress.close();
  }
}

Future<void> _downloadAndOpenLinkFile(
  BuildContext context,
  NavigatorState rootNav,
  LinkReader read,
  _LinkProgress progress, {
  required MediaRef link,
  required Uri uri,
  required LinkResolution resolution,
  String? targetVideoPlaylist,
}) async {
  final dir = newLinkCacheFolder(read(linkCacheDirectoryProvider));
  final name = resolution.fileName ?? 'Download';
  final bgCtrl = read(backgroundDownloadsProvider.notifier);
  final bgId = 'link_${DateTime.now().microsecondsSinceEpoch}';
  var sentToBackground = false;
  var retainCacheForPlayback = false;
  var latestReceived = 0;
  int? latestTotal = resolution.sizeBytes;

  final task = read(linkFetcherProvider).start(
    uri,
    File('${dir.path}/$name'),
    onProgress: (received, total) {
      latestReceived = received;
      latestTotal = total ?? latestTotal;
      progress.update(received, total);
      if (sentToBackground) {
        bgCtrl.updateProgress(bgId, received, total);
      }
    },
  );
  progress.onCancel = () {
    task.cancel();
    if (sentToBackground) bgCtrl.cancel(bgId);
  };
  progress.onBackground = () {
    if (sentToBackground) {
      progress.closeDialog();
      return;
    }
    sentToBackground = true;
    progress.closeDialog();
    bgCtrl.track(
      id: bgId,
      title: name,
      receivedBytes: latestReceived,
      totalBytes: latestTotal,
      onCancel: task.cancel,
      onReopenDialog: () {
        final ctx = rootNav.mounted ? rootNav.context : context;
        if (ctx.mounted) progress.reopen(ctx);
      },
      ownedCacheFolder: dir,
    );
  };
  progress.downloading(name, resolution.sizeBytes, canBackground: true);

  try {
    final File? fetched;
    try {
      fetched = await progress.guard(task.done);
    } on LinkFetchCancelled {
      if (sentToBackground) bgCtrl.dismiss(bgId);
      return;
    } on LinkFetchException catch (e) {
      progress.close();
      final msg = linkDownloadFailedMessage(e.statusCode);
      if (sentToBackground) {
        bgCtrl.markFailed(bgId, msg);
      }
      final toastCtx = context.mounted ? context : (rootNav.mounted ? rootNav.context : null);
      if (toastCtx != null && toastCtx.mounted) {
        DovoToast.show(toastCtx, msg, kind: DovoToastKind.error, icon: DovoIcons.error);
      }
      return;
    }
    progress.close();
    if (fetched == null) return;

    final file = LinkFile(
      path: fetched.path,
      name: name,
      url: link.pathOrUri,
      mimeType: resolution.mimeType,
      docKind: resolution.docKind,
      sizeBytes: fetched.lengthSync(),
    );

    if (sentToBackground) {
      bgCtrl.markCompleted(
        bgId,
        localPath: fetched.path,
        onOpen: (openCtx) => _presentDownloadedLinkFile(
          openCtx,
          read,
          file,
          kind: resolution.kind,
          ownedCacheDir: dir,
          targetVideoPlaylist: targetVideoPlaylist,
        ),
      );
      final toastCtx = context.mounted ? context : (rootNav.mounted ? rootNav.context : null);
      if (toastCtx != null && toastCtx.mounted) {
        DovoToast.show(
          toastCtx,
          'Downloaded $name',
          kind: DovoToastKind.success,
          icon: DovoIcons.checkCircle,
        );
      }
      return;
    }

    if (!context.mounted) return;
    retainCacheForPlayback = await _presentDownloadedLinkFile(
      context,
      read,
      file,
      kind: resolution.kind,
      ownedCacheDir: dir,
      targetVideoPlaylist: targetVideoPlaylist,
    );
  } finally {
    progress.close();
    if (!sentToBackground && !retainCacheForPlayback) {
      deleteLinkCacheFolder(dir);
    }
  }
}

Future<bool> _presentDownloadedLinkFile(
  BuildContext context,
  LinkReader read,
  LinkFile file, {
  required LinkKind kind,
  Directory? ownedCacheDir,
  String? targetVideoPlaylist,
}) async {
  final saves = _Saves();
  try {
    if (kind == LinkKind.image) {
      if (targetVideoPlaylist != null) {
        await _showNotPlayableForPlaylist(
          context,
          message: 'This link is a photo. Video Playlists only play videos and streams, not photos or documents.',
        );
        return false;
      }
      await _openImage(context, read, file, saves: saves);
      return false;
    }
    final lower = file.name.toLowerCase();
    if (lower.endsWith('.zip') || lower.endsWith('.cbz') || file.mimeType == 'application/zip') {
      final localFile = File(file.path);
      final localSource = LocalFileZipByteSource(localFile);
      ZipInspection? localInspection;
      var handedToSheet = false;
      try {
        localInspection = await ZipInspector.inspect(localSource, archiveName: file.name);
        if (!context.mounted) return false;
        if (targetVideoPlaylist != null && !localInspection.hasVideos) {
          await localSource.close();
          if (ownedCacheDir != null) deleteLinkCacheFolder(ownedCacheDir);
          if (!context.mounted) return false;
          await _showNotPlayableForPlaylist(
            context,
            message: "This archive doesn't contain any playable videos. Video Playlists only play videos, not documents or photos.",
          );
          return false;
        }
        handedToSheet = true;
        return await openArchiveInspector(
          context,
          localFile: localFile,
          archiveName: file.name,
          targetVideoPlaylist: targetVideoPlaylist,
          initialSource: localSource,
          initialInspection: localInspection,
          onProxyReleased:
              ownedCacheDir != null ? () => deleteLinkCacheFolder(ownedCacheDir) : null,
        );
      } catch (_) {
        if (handedToSheet) rethrow;
        // Fall through to sheet error state if inspection fails unexpectedly.
        if (!context.mounted) return false;
        return await openArchiveInspector(
          context,
          localFile: localFile,
          archiveName: file.name,
          targetVideoPlaylist: targetVideoPlaylist,
          onProxyReleased:
              ownedCacheDir != null ? () => deleteLinkCacheFolder(ownedCacheDir) : null,
        );
      } finally {
        if (!handedToSheet) {
          await localSource.close();
        }
      }
    }
    if (targetVideoPlaylist != null) {
      await _showNotPlayableForPlaylist(
        context,
        message: 'This link is a document. Video Playlists only play videos and streams, not photos or documents.',
      );
      return false;
    }
    await _openDocument(context, read, file, saves: saves);
    return false;
  } finally {
    await saves.settled();
  }
}

/// A `file://` link from the dialog: a photo or document opens in its viewer, the rest plays.
Future<void> _openLocal(
  BuildContext context,
  LinkReader read,
  MediaRef link, {
  required void Function(MediaRef media) play,
  String? targetVideoPlaylist,
}) async {
  final c = classify(fileName: link.pathOrUri);
  final viewable = c.decidedBy == ClassifiedBy.extension && (c.kind == FileKind.photo || c.kind == FileKind.document);
  if (!viewable) return play(link);
  if (targetVideoPlaylist != null) {
    await _showNotPlayableForPlaylist(
      context,
      message: 'This file is a ${c.kind == FileKind.photo ? 'photo' : 'document'}. Video Playlists only play videos and streams.',
    );
    return;
  }
  final file = LinkFile(path: link.pathOrUri, name: link.title, url: link.pathOrUri, docKind: c.docKind);
  if (c.kind == FileKind.photo) return _openImage(context, read, file);
  return _openDocument(context, read, file);
}

Future<void> _openImage(BuildContext context, LinkReader read, LinkFile file, {_Saves? saves}) =>
    _openImages(context, read, [file], saves: saves);

/// Shows [files] (photos) in the photo viewer, from the first; with [saves], its ⋯ menu offers
/// Save to Dovo for the photo on screen.
Future<void> _openImages(BuildContext context, LinkReader read, List<LinkFile> files, {_Saves? saves}) {
  final now = DateTime.now();
  final byId = <ItemId, LinkFile>{};
  final items = <PhotoGridItem>[
    for (final file in files)
      () {
        final id = ItemId.opaque(file.path);
        byId[id] = file;
        return PhotoGridItem(
          id: id,
          origin: PhotoOrigin.desktop,
          name: file.name,
          date: now,
          modifiedAt: now,
          thumbSource: file.path,
          sizeBytes: file.sizeBytes ?? 0,
          media: PhotoMediaItem(
            id: id,
            uri: file.path,
            name: file.name,
            modifiedAt: now,
            mimeType: file.mimeType ?? photoMimeTypeOf(file.name),
            sizeBytes: file.sizeBytes,
          ),
        );
      }(),
  ];
  final canSave = saves != null && read(importServiceProvider) != null;
  return openPhotoViewer(
    context,
    items,
    0,
    extraMenu: canSave
        ? (context, entry) => [
              if (byId[entry.item.id] case final file?)
                DovoMenuItem(
                  label: linkSaveLabel,
                  icon: DovoIcons.import,
                  onTap: () => saves.track(saveLinkFileToDovo(context, read, file)),
                ),
            ]
        : null,
  );
}

/// Shows files shared with Dovo for viewing only (the Share Extension's Open in Dovo), each in the
/// viewer for its kind with Save to Dovo: photos (all of them, when every file is one) in the photo
/// viewer, a document in the document viewer; a video or audio file goes to [play]. More than one
/// file of mixed kinds opens the first. Completes when the photo or document viewer closes, after
/// any save still copying; a played file stays until the cache sweep.
Future<bool> openSharedFiles(BuildContext context, LinkReader read, List<LinkFile> files, {required void Function(MediaRef media) play}) async {
  if (files.isEmpty) return false;
  final kinds = [for (final f in files) classify(mime: f.mimeType, fileName: f.name)];
  final saves = _Saves();
  try {
    if (kinds.every((k) => k.kind == FileKind.photo)) {
      await _openImages(context, read, files, saves: saves);
    } else if (kinds.first.kind == FileKind.photo) {
      await _openImages(context, read, [files.first], saves: saves);
    } else if (kinds.first.kind == FileKind.document) {
      final f = files.first;
      final file = f.docKind != null ? f : LinkFile(path: f.path, name: f.name, url: f.url, mimeType: f.mimeType, sizeBytes: f.sizeBytes, docKind: kinds.first.docKind);
      await _openDocument(context, read, file, saves: saves);
    } else {
      play(LibraryRepository.mediaRefForFile(files.first.path).copyWith(recordHistory: false));
      return false;
    }
  } finally {
    await saves.settled();
  }
  return true;
}

/// Opens local files picked via Open file directly without copying:
/// photos open in the photo viewer and documents in the document viewer (each with Save to Dovo);
/// videos and audio go to [play] (omitting transient mobile picker copies from Continue Watching
/// unless already inside Dovo's managed library folder).
Future<bool> openPickedFiles(
  BuildContext context,
  LinkReader read,
  List<String> paths, {
  required void Function(List<MediaRef> queue) play,
  LibraryStorage? storage,
}) async {
  if (paths.isEmpty) return false;
  final files = [
    for (final p in paths) LinkFile(path: p, name: _fileNameOf(p), url: p),
  ];
  final firstKind = classify(fileName: files.first.name).kind;
  if (firstKind == FileKind.photo || firstKind == FileKind.document) {
    return openSharedFiles(context, read, files, play: (m) => play([m]));
  }
  final store = storage ?? LibraryStorage();
  final refs = <MediaRef>[
    for (final p in paths)
      LibraryRepository.mediaRefForFile(p).copyWith(
        recordHistory: await store.isPersistentPath(p),
      ),
  ];
  play(refs);
  return false;
}

String _fileNameOf(String path) {
  final i = path.lastIndexOf(RegExp(r'[/\\]'));
  return i >= 0 && i + 1 < path.length ? path.substring(i + 1) : path;
}

Future<void> _openDocument(BuildContext context, LinkReader read, LinkFile file, {_Saves? saves}) async {
  final opener = read(linkDocumentOpenerProvider);
  if (opener == null) {
    DovoToast.show(context, "Documents can't be opened here.", kind: DovoToastKind.error, icon: DovoIcons.error);
    return;
  }
  final canSave = saves != null && read(importServiceProvider) != null;
  await opener(
    context,
    read,
    file,
    saveAction: canSave ? LinkSaveToDovoButton(onSave: (context) => saves.track(saveLinkFileToDovo(context, read, file))) : null,
  );
}

/// The label of Save to Dovo for a linked photo or document.
const String linkSaveLabel = 'Save to Dovo';

/// Imports the linked [file] into the library (a copy; the same content already there is not
/// added twice) and says so; true when it is in the library afterwards.
Future<bool> saveLinkFileToDovo(BuildContext context, LinkReader read, LinkFile file) async {
  final imports = read(importServiceProvider);
  if (imports == null) return false;
  ImportItem? item;
  try {
    item = await imports.result(imports.enqueue(
      ImportSource.file(file.path, displayName: file.name, mime: file.mimeType, sourceHint: SourceHint.player),
      duplicates: DuplicatePolicy.skip,
    ));
  } on Object {
    item = null;
  }
  final saved = (item?.entry ?? item?.duplicateOf) != null;
  if (context.mounted) {
    DovoToast.show(
      context,
      !saved ? "Couldn't save to Dovo" : (item!.state == ImportItemState.skipped ? 'Already in Dovo' : 'Saved to Dovo'),
      kind: saved ? DovoToastKind.success : DovoToastKind.error,
      icon: saved ? DovoIcons.checkCircle : DovoIcons.error,
    );
  }
  return saved;
}

/// Saves still copying the cache file: the file stays until they finish.
final class _Saves {
  final List<Future<Object?>> _running = [];

  Future<T> track<T>(Future<T> save) {
    _running.add(save);
    return save;
  }

  Future<void> settled() => Future.wait(_running.map((f) => f.catchError((Object _) => null)));
}

/// Asks what to do with a link nothing opens; true to try it in the player anyway (offered when
/// the link could not be checked, or in open-link mode when its type is unknown).
Future<bool> _showProblem(
  BuildContext context,
  LinkResolution resolution, {
  bool playlistMode = false,
}) async {
  final tryPlayer = resolution.problem == LinkProblem.unreachable ||
      (!playlistMode && resolution.problem == LinkProblem.unsupported);
  final choice = await showDovoDialog<bool>(
    context,
    builder: (context) => DovoDialog(
      key: const ValueKey('link-problem'),
      icon: DovoIcons.linkOff,
      title: playlistMode ? "Can't add to Video Playlist" : "Can't open this link",
      message: resolution.message,
      actions: [
        if (tryPlayer)
          DovoButton.secondary(
            label: playlistMode ? 'Add anyway' : 'Play anyway',
            icon: playlistMode ? DovoIcons.add : DovoIcons.play,
            onPressed: () => Navigator.of(context).pop(true),
          ),
        DovoButton.primary(label: 'OK', onPressed: () => Navigator.of(context).pop(false)),
      ],
    ),
  );
  return choice == true;
}

Future<void> _showNotPlayableForPlaylist(
  BuildContext context, {
  required String message,
}) =>
    showDovoDialog<void>(
      context,
      builder: (context) => DovoDialog(
        key: const ValueKey('link-problem'),
        icon: DovoIcons.linkOff,
        title: "Can't add to Video Playlist",
        message: message,
        actions: [
          DovoButton.primary(label: 'OK', onPressed: () => Navigator.of(context).pop()),
        ],
      ),
    );

// ---------------------------------------------------------------------------------------------
// Progress.
// ---------------------------------------------------------------------------------------------

@immutable
final class _ProgressState {
  const _ProgressState({
    this.name,
    this.received = 0,
    this.total,
    this.downloading = false,
    this.canBackground = false,
    this.checkingArchive = false,
    this.closed = false,
  });

  final String? name;
  final int received;
  final int? total;
  final bool downloading;
  final bool canBackground;
  final bool checkingArchive;
  final bool closed;

  double? get fraction => !downloading || total == null || total! <= 0 ? null : (received / total!).clamp(0.0, 1.0);

  _ProgressState copyWith({
    String? name,
    int? received,
    int? total,
    bool? downloading,
    bool? canBackground,
    bool? checkingArchive,
    bool? closed,
  }) =>
      _ProgressState(
        name: name ?? this.name,
        received: received ?? this.received,
        total: total ?? this.total,
        downloading: downloading ?? this.downloading,
        canBackground: canBackground ?? this.canBackground,
        checkingArchive: checkingArchive ?? this.checkingArchive,
        closed: closed ?? this.closed,
      );
}

/// The check and download of one link: a dialog after [linkProgressDelay], with Cancel
/// and In background once downloading begins.
final class _LinkProgress {
  _LinkProgress(this.context);

  final BuildContext context;
  final ValueNotifier<_ProgressState> state = ValueNotifier(const _ProgressState());
  final Completer<void> _cancelled = Completer<void>();

  /// Stops the running download on Cancel.
  VoidCallback? onCancel;

  /// Moves the dialog into background mode without cancelling the download.
  VoidCallback? onBackground;

  Timer? _timer;
  bool _closed = false;

  void start() => _timer = Timer(linkProgressDelay, () => _show(context));

  void _show(BuildContext targetContext) {
    if (_closed || !targetContext.mounted) return;
    unawaited(showDovoDialog<void>(
      targetContext,
      barrierDismissible: false,
      builder: (_) => _LinkProgressDialog(
        state: state,
        onCancel: cancel,
        onBackground: () => onBackground?.call(),
      ),
    ));
  }

  /// Re-opens the progress dialog from the Library header button or Dynamic Island/notification tap.
  void reopen(BuildContext targetContext) {
    if (_cancelled.isCompleted || !_closed || !targetContext.mounted) return;
    _timer?.cancel();
    _closed = false;
    state.value = state.value.copyWith(closed: false);
    _show(targetContext);
  }

  /// Hides the dialog while keeping the underlying download running.
  void closeDialog() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    state.value = state.value.copyWith(closed: true);
  }

  /// [work]'s result, or null once Cancel is tapped.
  Future<T?> guard<T>(Future<T> work) async {
    final result = await Future.any<Object?>([work, _cancelled.future.then((_) => _cancelledMarker)]);
    return identical(result, _cancelledMarker) ? null : result as T;
  }

  bool get isCancelled => _cancelled.isCompleted;

  void checkingArchive(String name) {
    state.value = state.value.copyWith(
      name: name,
      checkingArchive: true,
      downloading: false,
      canBackground: false,
    );
  }

  void downloading(String name, int? total, {bool canBackground = false}) {
    state.value = state.value.copyWith(
      name: name,
      total: total,
      checkingArchive: false,
      downloading: true,
      canBackground: canBackground,
    );
  }

  void update(int received, int? total) {
    state.value = state.value.copyWith(received: received, total: total);
  }

  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    onCancel?.call();
    close();
  }

  /// Closes the dialog (if it showed); it pops itself on the change.
  void close() => closeDialog();
}

const Object _cancelledMarker = Object();

class _LinkProgressDialog extends StatefulWidget {
  const _LinkProgressDialog({
    required this.state,
    required this.onCancel,
    this.onBackground,
  });

  final ValueListenable<_ProgressState> state;
  final VoidCallback onCancel;
  final VoidCallback? onBackground;

  @override
  State<_LinkProgressDialog> createState() => _LinkProgressDialogState();
}

class _LinkProgressDialogState extends State<_LinkProgressDialog> {
  bool _popped = false;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onState);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onState());
  }

  @override
  void dispose() {
    widget.state.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    if (!mounted) return;
    if (widget.state.value.closed && !_popped) {
      _popped = true;
      final route = ModalRoute.of(context);
      final navigator = Navigator.of(context);
      if (route == null) return;
      if (route.isCurrent) {
        navigator.pop();
      } else {
        navigator.removeRoute(route);
      }
      return;
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state.value;
    final total = s.total;
    final detail = !s.downloading
        ? null
        : total == null
            ? formatFileSize(s.received)
            : '${formatFileSize(s.received)} of ${formatFileSize(total)}';
    return PopScope(
      canPop: false,
      child: DovoDialog(
        key: const ValueKey('link-progress'),
        icon: s.downloading ? DovoIcons.download : DovoIcons.link,
        title: s.downloading
            ? 'Downloading'
            : (s.checkingArchive ? 'Inspecting archive' : 'Opening link'),
        message: s.downloading
            ? s.name
            : (s.checkingArchive ? 'Checking ${s.name ?? 'archive'} contents…' : 'Checking what this link is…'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DovoProgressBar(value: s.fraction, semanticLabel: s.downloading ? 'Downloading' : 'Checking the link'),
            if (detail != null) ...[
              const SizedBox(height: DovoSpacing.sm),
              Text(detail, style: DovoTextStyles.footnote, maxLines: 1, overflow: TextOverflow.ellipsis),
            ],
          ],
        ),
        actions: [
          DovoButton.secondary(label: 'Cancel', onPressed: widget.onCancel),
          if (s.downloading && s.canBackground && widget.onBackground != null)
            DovoButton.primary(label: 'In background', onPressed: widget.onBackground),
        ],
      ),
    );
  }
}

/// The Save to Dovo button of a linked document's viewer: a spinner while it copies, a check once
/// the file is in the library.
class LinkSaveToDovoButton extends StatefulWidget {
  /// A button running [onSave] (true: saved).
  const LinkSaveToDovoButton({super.key, required this.onSave});

  /// Saves the file.
  final Future<bool> Function(BuildContext context) onSave;

  @override
  State<LinkSaveToDovoButton> createState() => _LinkSaveToDovoButtonState();
}

class _LinkSaveToDovoButtonState extends State<LinkSaveToDovoButton> {
  bool _saving = false;
  bool _saved = false;

  Future<void> _save() async {
    setState(() => _saving = true);
    final saved = await widget.onSave(context);
    if (mounted) {
      setState(() {
        _saving = false;
        _saved = saved;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_saving) {
      return const SizedBox.square(dimension: 44, child: Center(child: DovoSpinner(size: 20, semanticLabel: 'Saving to Dovo')));
    }
    return DovoIconButton(
      key: const ValueKey('link-save-to-dovo'),
      icon: _saved ? DovoIcons.checkCircle : DovoIcons.import,
      size: 44,
      tooltip: _saved ? 'Saved to Dovo' : linkSaveLabel,
      semanticLabel: _saved ? 'Saved to Dovo' : linkSaveLabel,
      onPressed: _saved ? null : _save,
    );
  }
}
