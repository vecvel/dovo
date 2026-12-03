import 'dart:async';
import 'dart:io';

import 'package:dovo_data/dovo_data.dart' show VideoPlaylistException;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../library/file_actions/file_action_providers.dart';
import '../controllers/providers.dart' show dovoOpenPlayerProvider;
import '../library/files/library_store_providers.dart';
import '../library/filters/entry_widgets.dart' show formatFileSize;
import '../library/import/import_providers.dart';
import '../library/library_actions.dart';
import '../library/library_format.dart';
import '../library/library_providers.dart';
import 'video_merge_port.dart';
import 'zip_extractor.dart';
import 'zip_inspector.dart';
import 'zip_stream_proxy.dart';

/// Opens Dovo's intelligent archive inspector sheet for either a [localFile]
/// (optionally linked to a Dovo library [libraryEntryId]) or a [remoteUri].
///
/// Inspects the ZIP Central Directory before extracting so the user can:
/// - Stream uncompressed video archives directly (`Play without extracting`)
/// - Merge videos into one playable MP4 without duplicate files
/// - Map videos directly into a Video Playlist
/// - Extract mixed archives mapped automatically by type (Videos, Photos,
///   Documents, Audio) with option to delete or keep the archive afterwards.
Future<bool> openArchiveInspector(
  BuildContext context, {
  File? localFile,
  Uri? remoteUri,
  String? archiveName,
  EntryId? libraryEntryId,
  FolderId? targetFolder,
  String? targetVideoPlaylist,
  ZipByteSource? initialSource,
  ZipInspection? initialInspection,
  VoidCallback? onDownloadRemoteArchive,
  VoidCallback? onProxyReleased,
  VoidCallback? onOpenPlayer,
}) async {
  assert(localFile != null || remoteUri != null);
  final resolvedName = archiveName ??
      (localFile != null
          ? p.basename(localFile.path)
          : (remoteUri!.pathSegments.isNotEmpty
              ? Uri.decodeComponent(remoteUri.pathSegments.last)
              : 'Archive.zip'));

  final retained = await showDovoSheet<bool>(
    context,
    title: resolvedName,
    builder: (sheetCtx) => _ArchiveInspectorSheet(
      localFile: localFile,
      remoteUri: remoteUri,
      archiveName: resolvedName,
      libraryEntryId: libraryEntryId,
      targetFolder: targetFolder,
      targetVideoPlaylist: targetVideoPlaylist,
      initialSource: initialSource,
      initialInspection: initialInspection,
      onDownloadRemoteArchive: onDownloadRemoteArchive,
      onProxyReleased: onProxyReleased,
      onOpenPlayer: onOpenPlayer,
    ),
  );
  return retained == true;
}

class _ArchiveInspectorSheet extends ConsumerStatefulWidget {
  const _ArchiveInspectorSheet({
    required this.localFile,
    required this.remoteUri,
    required this.archiveName,
    required this.libraryEntryId,
    required this.targetFolder,
    required this.targetVideoPlaylist,
    required this.initialSource,
    required this.initialInspection,
    required this.onDownloadRemoteArchive,
    required this.onProxyReleased,
    required this.onOpenPlayer,
  });

  final File? localFile;
  final Uri? remoteUri;
  final String archiveName;
  final EntryId? libraryEntryId;
  final FolderId? targetFolder;
  final String? targetVideoPlaylist;
  final ZipByteSource? initialSource;
  final ZipInspection? initialInspection;
  final VoidCallback? onDownloadRemoteArchive;
  final VoidCallback? onProxyReleased;
  final VoidCallback? onOpenPlayer;

  @override
  ConsumerState<_ArchiveInspectorSheet> createState() =>
      _ArchiveInspectorSheetState();
}

class _ArchiveInspectorSheetState extends ConsumerState<_ArchiveInspectorSheet> {
  ZipByteSource? _source;
  bool _sourceHandedToProxy = false;
  ZipInspection? _inspection;
  Object? _error;
  bool _loading = true;
  bool _deleteArchiveAfter = true;
  bool _busy = false;
  bool _cancelled = false;
  ZipExtractProgress? _progress;

  bool get _canDeleteLocalArchive => widget.localFile != null;

  @override
  void initState() {
    super.initState();
    if (widget.initialSource != null && widget.initialInspection != null) {
      _source = widget.initialSource;
      _inspection = widget.initialInspection;
      _loading = false;
    } else {
      unawaited(_inspect());
    }
  }

  @override
  void dispose() {
    if (!_sourceHandedToProxy) {
      unawaited(_source?.close());
    }
    super.dispose();
  }

  Future<void> _inspect() async {
    try {
      final isZipLike = _isZipFileName(widget.archiveName);
      if (!isZipLike) {
        throw const ZipInspectException(
          'Previewing contents before extracting is available for ZIP archives.',
        );
      }
      final source = widget.localFile != null
          ? LocalFileZipByteSource(widget.localFile!)
          : HttpRangeZipByteSource(widget.remoteUri!);
      _source = source;
      final inspection = await ZipInspector.inspect(
        source,
        archiveName: widget.archiveName,
      );
      if (!mounted) return;
      setState(() {
        _inspection = inspection;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  Future<void> _deleteArchive() async {
    final entryId = widget.libraryEntryId;
    final store = ref.read(libraryStoreProvider);
    if (entryId != null && store != null) {
      await store.write((w, _) => w.purgeEntries([entryId]));
      ref.read(libraryControllerProvider.notifier).refresh();
      return;
    }
    final file = widget.localFile;
    if (file != null && await file.exists()) {
      await file.delete().catchError((_) => file);
    }
  }

  Future<void> _playWithoutExtracting() async {
    final source = _source;
    final info = _inspection;
    if (source == null || info == null) return;
    setState(() => _busy = true);
    try {
      final groupKey = 'archive_${DateTime.now().microsecondsSinceEpoch}';
      final List<MediaRef> refs;
      if (info.orderedVideos.length > 1 && defaultTargetPlatform == TargetPlatform.iOS) {
        final merged = await ZipStreamProxy.instance.registerMergedStream(
          source,
          info.orderedVideos,
          archiveTitle: widget.archiveName,
          groupKey: groupKey,
          ownSource: true,
          onRelease: widget.onProxyReleased,
        );
        refs = [merged];
      } else {
        refs = await ZipStreamProxy.instance.registerMediaSequence(
          source,
          info.orderedVideos,
          archiveTitle: widget.archiveName,
          groupKey: groupKey,
          ownSource: true,
          onRelease: widget.onProxyReleased,
        );
      }
      _sourceHandedToProxy = true;
      if (!mounted) return;
      if (widget.targetVideoPlaylist != null && refs.isNotEmpty) {
        await addToVideoPlaylistWithFeedback(
          context,
          ref,
          widget.targetVideoPlaylist!,
          refs,
        );
      }
      if (!mounted) return;
      final openPlayer = widget.onOpenPlayer ?? ref.read(dovoOpenPlayerProvider);
      Navigator.of(context).pop(true);
      dovoPlayItems(ref, refs);
      openPlayer?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      DovoToast.show(
        context,
        e.toString(),
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
    }
  }

  Future<void> _extractToLibrary({bool makeVideoPlaylist = false}) async {
    final source = _source;
    final info = _inspection;
    final imports = ref.read(importServiceProvider);
    if (source == null || info == null || imports == null) return;

    String? playlistName = widget.targetVideoPlaylist;
    if (makeVideoPlaylist && playlistName == null) {
      final created = await _promptPlaylistOrPickExisting(info.archiveName);
      if (created == null || !mounted) return;
      playlistName = created;
    }

    setState(() {
      _busy = true;
      _cancelled = false;
      _progress = ZipExtractProgress(
        completedFiles: 0,
        totalFiles: info.entries.length,
        currentFileName: info.entries.first.fileName,
        bytesProcessed: 0,
        totalBytes: info.totalUncompressedBytes,
      );
    });

    final entriesToExtract = widget.targetVideoPlaylist != null || (makeVideoPlaylist && info.onlyVideos)
        ? info.orderedVideos
        : info.entries;

    final outcome = await ZipExtractor.extractToLibrary(
      source: source,
      entries: entriesToExtract,
      imports: imports,
      targetFolder: widget.targetFolder,
      deleteArchiveAfter: _canDeleteLocalArchive && _deleteArchiveAfter,
      localArchiveFile: widget.localFile,
      onDeleteArchive: _canDeleteLocalArchive ? _deleteArchive : null,
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
      isCancelled: () => _cancelled,
    );

    if (!mounted) return;
    ref.read(libraryControllerProvider.notifier).refresh();

    if (_cancelled) {
      setState(() {
        _busy = false;
        _progress = null;
      });
      return;
    }

    if (outcome.allResolvedEntries.isEmpty) {
      setState(() {
        _busy = false;
        _progress = null;
      });
      DovoToast.show(
        context,
        outcome.error ?? 'Could not extract files from archive.',
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
      return;
    }

    final store = ref.read(libraryStoreProvider);
    if (playlistName != null && store != null) {
      final videoEntries = outcome.allResolvedEntries
          .where((e) => e.kind == FileKind.video)
          .toList(growable: false);
      final refs = [
        for (final entry in videoEntries)
          MediaRef(
            id: entry.id.value,
            title: entry.displayName,
            pathOrUri: store.paths.entryFile(entry.id, entry.displayName),
            fileSize: entry.sizeBytes,
          ),
      ];
      if (refs.isNotEmpty) {
        await addToVideoPlaylistWithFeedback(context, ref, playlistName, refs);
      }
    }

    if (!mounted) return;
    Navigator.of(context).pop();
    final msg = _summaryMessage(outcome, playlistName: playlistName);
    showDovoSuccess(context, msg);
  }

  Future<void> _mergeIntoOneVideo() async {
    final source = _source;
    final info = _inspection;
    final imports = ref.read(importServiceProvider);
    final mergePort = ref.read(videoMergePortProvider);
    if (source == null || info == null || imports == null || mergePort == null) {
      DovoToast.show(
        context,
        'Video merging is unavailable here.',
        kind: DovoToastKind.info,
      );
      return;
    }

    setState(() {
      _busy = true;
      _cancelled = false;
      _progress = ZipExtractProgress(
        completedFiles: 0,
        totalFiles: info.orderedVideos.length,
        currentFileName: 'Preparing merge…',
        bytesProcessed: 0,
        totalBytes: info.totalUncompressedBytes,
      );
    });

    final result = await ZipExtractor.mergeVideosToLibrary(
      source: source,
      videos: info.orderedVideos,
      archiveTitle: widget.archiveName,
      imports: imports,
      mergePort: mergePort,
      targetFolder: widget.targetFolder,
      deleteArchiveAfter: _canDeleteLocalArchive && _deleteArchiveAfter,
      localArchiveFile: widget.localFile,
      onDeleteArchive: _canDeleteLocalArchive ? _deleteArchive : null,
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
      isCancelled: () => _cancelled,
    );

    if (!mounted) return;
    if (result.cancelled || _cancelled) {
      setState(() {
        _busy = false;
        _progress = null;
      });
      return;
    }
    ref.read(libraryControllerProvider.notifier).refresh();

    final entry = result.mergedEntry;
    final store = ref.read(libraryStoreProvider);
    if (entry == null || store == null) {
      setState(() {
        _busy = false;
        _progress = null;
      });
      DovoToast.show(
        context,
        result.error ?? 'Could not merge videos from archive.',
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
      return;
    }

    final mergedRef = MediaRef(
      id: entry.id.value,
      title: entry.displayName,
      pathOrUri: store.paths.entryFile(entry.id, entry.displayName),
      fileSize: entry.sizeBytes,
    );

    if (widget.targetVideoPlaylist != null) {
      await addToVideoPlaylistWithFeedback(
        context,
        ref,
        widget.targetVideoPlaylist!,
        [mergedRef],
      );
    }

    if (!mounted) return;
    Navigator.of(context).pop();
    showDovoSuccess(
      context,
      result.deletedArchive
          ? 'Merged into "${entry.displayName}" and removed archive.'
          : 'Merged into "${entry.displayName}".',
    );
  }

  Future<String?> _promptPlaylistOrPickExisting(String archiveName) async {
    final suggested = archiveName.replaceAll(
      RegExp(r'\.(zip|cbz)$', caseSensitive: false),
      '',
    );
    final library = ref.read(libraryControllerProvider.notifier);
    final name = await showDovoPrompt(
      context,
      title: 'New Video Playlist',
      initialValue: suggested,
      hint: 'Video Playlist name',
      confirmLabel: 'Create & Add',
      prefixIcon: DovoIcons.videoPlaylist,
      validator: (v) => library.validateVideoPlaylistName(v),
    );
    if (name == null) return null;
    try {
      return await library.createVideoPlaylist(name);
    } on VideoPlaylistException catch (e) {
      if (mounted) showDovoError(context, e);
      return null;
    }
  }

  Future<void> _openInAnotherApp() async {
    final file = widget.localFile;
    final port = ref.read(fileOutPortProvider);
    if (file == null || port == null) return;
    await port.openIn(OutFile(path: file.path, displayName: widget.archiveName));
  }

  static String _summaryMessage(
    ZipExtractOutcome outcome, {
    String? playlistName,
  }) {
    final total = outcome.allResolvedEntries.length;
    final base = playlistName != null
        ? 'Added $total ${total == 1 ? 'video' : 'videos'} to "$playlistName"'
        : outcome.importedEntries.isEmpty
            ? 'All $total files were already in Dovo Library'
            : 'Extracted ${outcome.importedEntries.length} ${outcome.importedEntries.length == 1 ? 'file' : 'files'} to Dovo Library';
    return outcome.deletedArchive ? '$base and removed archive.' : '$base.';
  }

  static bool _isZipFileName(String name) {
    final ext = p.extension(name).toLowerCase();
    return ext == '.zip' || ext == '.cbz';
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DovoSpinner(size: 28),
              SizedBox(height: 12),
              Text(
                'Inspecting archive contents…',
                style: DovoTextStyles.caption,
              ),
            ],
          ),
        ),
      );
    }

    if (_busy && _progress != null) {
      final pInfo = _progress!;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DovoProgressBar(value: pInfo.fraction),
          const SizedBox(height: 10),
          Text(
            pInfo.currentFileName.isEmpty
                ? 'Finishing…'
                : '${pInfo.currentFileName} (${pInfo.completedFiles}/${pInfo.totalFiles})',
            style: DovoTextStyles.bodySecondary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 16),
          DovoButton.secondary(
            label: 'Cancel',
            onPressed: () {
              setState(() => _cancelled = true);
              unawaited(ref.read(videoMergePortProvider)?.cancelMerge());
            },
          ),
        ],
      );
    }

    if (_error != null) {
      final rangeUnsupported =
          _error is ZipInspectException && (_error as ZipInspectException).rangeUnsupported;
      final message = _error is ZipInspectException
          ? (_error as ZipInspectException).message
          : 'Could not read this archive.';
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(message, style: DovoTextStyles.bodySecondary),
          const SizedBox(height: 16),
          if (rangeUnsupported && widget.onDownloadRemoteArchive != null)
            DovoButton.primary(
              label: 'Download archive',
              onPressed: () {
                Navigator.of(context).pop();
                widget.onDownloadRemoteArchive?.call();
              },
            ),
          if (widget.localFile != null && ref.read(fileOutPortProvider) != null)
            DovoButton.secondary(
              label: 'Open in another app',
              onPressed: _openInAnotherApp,
            ),
        ],
      );
    }

    final info = _inspection!;
    if (info.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Text('This archive has no supported files.', style: DovoTextStyles.bodySecondary),
      );
    }

    final importsAvailable = ref.watch(importServiceProvider) != null;
    final mergeAvailable = ref.watch(videoMergePortProvider) != null;
    final canPlayUnextracted = info.hasVideos && info.allVideosStored;
    final countsSummary = _countsLine(info);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '$countsSummary • ${formatFileSize(info.totalUncompressedBytes)}',
          style: DovoTextStyles.bodySecondary,
        ),
        if (widget.targetVideoPlaylist != null && !info.hasVideos) ...[
          const SizedBox(height: DovoSpacing.xs),
          const Text(
            'This archive has no playable videos. Video Playlists only play videos, not documents or photos.',
            style: DovoTextStyles.bodySecondary,
          ),
        ] else if (info.hasEncrypted) ...[
          const SizedBox(height: DovoSpacing.xs),
          const Text(
            'Password-protected archives cannot be extracted inside Dovo yet.',
            style: DovoTextStyles.caption,
          ),
          const SizedBox(height: 12),
          if (widget.localFile != null && ref.read(fileOutPortProvider) != null)
            DovoButton.primary(
              label: 'Open in another app',
              onPressed: _openInAnotherApp,
            ),
        ] else ...[
          const SizedBox(height: DovoSpacing.md),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: info.entries.length > 30 ? 31 : info.entries.length,
              separatorBuilder: (_, __) => const SizedBox(height: 4),
              itemBuilder: (_, idx) {
                if (idx == 30) {
                  return Text(
                    '+ ${info.entries.length - 30} more files',
                    style: DovoTextStyles.caption,
                  );
                }
                final e = info.entries[idx];
                return Row(
                  children: [
                    DovoIcon(_iconForKind(e.kind), size: 16, color: DovoColors.textSecondary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        e.fileName,
                        style: DovoTextStyles.caption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      formatFileSize(e.uncompressedSize),
                      style: DovoTextStyles.caption,
                    ),
                  ],
                );
              },
            ),
          ),
          if (_canDeleteLocalArchive) ...[
            const SizedBox(height: 10),
            DovoSwitchRow(
              title: 'Delete archive after extracting',
              value: _deleteArchiveAfter,
              onChanged: (v) => setState(() => _deleteArchiveAfter = v),
            ),
          ],
          const SizedBox(height: 14),
          if (canPlayUnextracted) ...[
            DovoButton.primary(
              label: info.videos.length > 1
                  ? 'Play merged without extracting'
                  : 'Play without extracting',
              onPressed: _playWithoutExtracting,
            ),
            const SizedBox(height: 8),
          ],
          if (info.hasVideos && info.videos.length > 1 && importsAvailable && mergeAvailable) ...[
            DovoButton.secondary(
              label: widget.targetVideoPlaylist != null
                  ? 'Merge & add to "${widget.targetVideoPlaylist}"'
                  : 'Merge into 1 MP4 video',
              onPressed: _mergeIntoOneVideo,
            ),
            const SizedBox(height: 8),
          ],
          if (widget.targetVideoPlaylist != null) ...[
            if (importsAvailable && info.hasVideos) ...[
              DovoButton.secondary(
                label: 'Extract & add to "${widget.targetVideoPlaylist}"',
                onPressed: () => _extractToLibrary(makeVideoPlaylist: true),
              ),
            ],
          ] else if (info.onlyVideos && importsAvailable) ...[
            DovoButton.secondary(
              label: 'Make Video Playlist from ${info.videos.length} videos',
              onPressed: () => _extractToLibrary(makeVideoPlaylist: true),
            ),
            const SizedBox(height: 8),
            DovoButton.secondary(
              label: 'Extract videos to Dovo Library',
              onPressed: () => _extractToLibrary(makeVideoPlaylist: false),
            ),
          ] else if (importsAvailable) ...[
            DovoButton.primary(
              label: 'Extract & organize in Dovo Library',
              onPressed: () => _extractToLibrary(makeVideoPlaylist: false),
            ),
            if (info.hasVideos) ...[
              const SizedBox(height: 8),
              DovoButton.secondary(
                label: 'Extract & make Video Playlist (${info.videos.length} videos)',
                onPressed: () => _extractToLibrary(makeVideoPlaylist: true),
              ),
            ],
          ],
          if (widget.localFile == null && widget.onDownloadRemoteArchive != null) ...[
            const SizedBox(height: 8),
            DovoButton.secondary(
              label: 'Download archive to Dovo',
              onPressed: () {
                Navigator.of(context).pop();
                widget.onDownloadRemoteArchive?.call();
              },
            ),
          ],
        ],
      ],
    );
  }

  static String _countsLine(ZipInspection info) {
    final parts = <String>[];
    if (info.videos.isNotEmpty) parts.add(formatCount(info.videos.length, 'video'));
    if (info.photos.isNotEmpty) parts.add(formatCount(info.photos.length, 'photo'));
    if (info.audio.isNotEmpty) parts.add('${info.audio.length} audio');
    if (info.documents.isNotEmpty) parts.add(formatCount(info.documents.length, 'document'));
    return parts.join(' • ');
  }

  static DovoIconData _iconForKind(FileKind kind) => switch (kind) {
        FileKind.video => DovoIcons.videos,
        FileKind.photo => DovoIcons.photos,
        FileKind.audio => DovoIcons.audio,
        FileKind.document => DovoIcons.document,
        FileKind.other => DovoIcons.file,
      };
}
