import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import '../links/link_open.dart' show openAnyLink;
import '../player/link_save.dart' show isSaveableLink, linkSaveControllerProvider, linkSaveMenuEntries, saveLinkToDovo;
import '../player/resume_frames.dart';
import '../share/wifi_share_entries.dart' show wifiShareOffered;
import '../share/wifi_share_items.dart' show wifiShareKindOf;
import '../share/wifi_share_sheets.dart' show WifiShareLabels, shareOnWifi;
import 'file_actions/file_action_providers.dart';
import 'file_actions/file_action_runner.dart' show anchorOf, runFileAction;
import 'file_actions/file_action_sheets.dart' show showFileActionsMenu, showFileInfoSheet;
import 'file_actions/library_entry_media_item.dart' show localVideoItemOfMedia, mediaItemOfLibraryEntry, resolveFileEntryForMedia;
import 'files/library_store_providers.dart';
import 'home/home_resume_frame.dart' show homeLocalMediaThumbnail;
import 'import/import_providers.dart';
import 'library_actions.dart';
import 'library_format.dart';
import 'library_providers.dart';
import 'library_widgets.dart';
import 'media_picker.dart';
import 'open_link_dialog.dart';
import 'video_library_picker.dart';

/// A video playlist: play/shuffle, add videos or links, reorder by dragging, rename and delete.
class DovoVideoPlaylistScreen extends ConsumerStatefulWidget {
  const DovoVideoPlaylistScreen({
    super.key,
    required this.name,
    required this.onBack,
    required this.onOpenPlayer,
    required this.onRenamed,
  });

  final String name;
  final VoidCallback onBack;
  final VoidCallback onOpenPlayer;

  /// Called with the new name after a rename so the route can be updated.
  final ValueChanged<String> onRenamed;

  @override
  ConsumerState<DovoVideoPlaylistScreen> createState() => _DovoVideoPlaylistScreenState();
}

class _DovoVideoPlaylistScreenState extends ConsumerState<DovoVideoPlaylistScreen> {
  late String _name = widget.name;
  List<MediaRef>? _lastItems;
  List<MediaRef>? _optimisticOrder;
  int _pendingMoves = 0;
  bool _closing = false;
  bool _busy = false;

  @override
  void didUpdateWidget(DovoVideoPlaylistScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name) _name = widget.name;
  }

  MediaRef _resolveItem(MediaRef media) {
    final store = ref.read(libraryStoreProvider);
    final repo = ref.read(libraryRepositoryProvider);
    final entry = resolveFileEntryForMedia(store, repo, media);
    if (entry != null && !entry.isTrashed && store != null) {
      final resolved = LibraryRepository.mediaRefForFile(store.paths.entryFile(entry.id, entry.displayName));
      return media.duration == Duration.zero ? resolved : resolved.copyWith(duration: media.duration);
    }
    return media;
  }

  void _playFrom(List<MediaRef> items, int index, {bool shuffle = false}) {
    final resolved = [for (final item in items) _resolveItem(item)];
    if (!LibraryRepository.mediaExists(resolved[index])) {
      DovoToast.show(
        context,
        "This file isn't available anymore. It may have been moved or deleted.",
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
      return;
    }
    final playable = [
      for (var i = 0; i < resolved.length; i++)
        if (i == index || LibraryRepository.mediaExists(resolved[i])) resolved[i],
    ];
    dovoPlayItems(ref, playable, startIndex: playable.indexOf(resolved[index]), shuffle: shuffle);
    widget.onOpenPlayer();
  }

  void _playAll(List<MediaRef> items, {bool shuffle = false}) {
    final resolved = [for (final item in items) _resolveItem(item)];
    final playable = resolved.where(LibraryRepository.mediaExists).toList();
    if (playable.isEmpty) {
      DovoToast.show(
        context,
        "None of these videos are available. They may have been moved or deleted.",
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
      return;
    }
    dovoPlayItems(ref, playable, shuffle: shuffle);
    widget.onOpenPlayer();
  }

  Future<void> _addVideos() async {
    if (_busy) return;
    _busy = true;
    try {
      final store = ref.read(libraryStoreProvider);
      final List<MediaRef> refs;
      if (store != null) {
        final existing = ref.read(videoPlaylistItemsProvider(_name)) ?? const [];
        refs = await showDovoLibraryVideoPicker(
          context,
          alreadyAddedPaths: {for (final m in existing) _resolveItem(m).pathOrUri},
        );
      } else {
        refs = await pickVideoRefs();
      }
      if (refs.isNotEmpty && mounted) await addToVideoPlaylistWithFeedback(context, ref, _name, refs);
    } catch (e) {
      if (mounted) showDovoError(context, e);
    } finally {
      _busy = false;
    }
  }

  Future<void> _addLink() async {
    final store = ref.read(libraryStoreProvider);
    final imports = ref.read(importServiceProvider);
    final savePort = ref.read(linkSaveControllerProvider.notifier).port;
    final canSave = store != null && imports != null && savePort != null;
    final choice = await showDovoAddLinkOptionsDialog(context, offerSaveToDovo: canSave);
    if (choice == null || !mounted) return;
    final resolved = _resolveItem(choice.media);
    await openAnyLink(
      context,
      ref.read,
      resolved,
      targetVideoPlaylist: _name,
      play: (verifiedMedia) => unawaited(_commitVerifiedPlaylistLink(
        verifiedMedia,
        saveToDovo: choice.saveToDovo,
        allowsInsecure: savePort?.allowsInsecureLinks ?? true,
      )),
    );
  }

  Future<void> _commitVerifiedPlaylistLink(
    MediaRef media, {
    required bool saveToDovo,
    required bool allowsInsecure,
  }) async {
    await addToVideoPlaylistWithFeedback(context, ref, _name, [media]);
    if (!mounted || !saveToDovo || !media.isRemote) return;
    if (isSaveableLink(media.pathOrUri, allowInsecure: allowsInsecure)) {
      unawaited(saveLinkToDovo(context, ref, media));
    } else {
      DovoToast.show(
        context,
        'Added as a stream link. Live streams cannot be downloaded offline.',
        icon: DovoIcons.info,
      );
    }
  }

  Future<void> _enqueueNext(MediaRef media) async {
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, [media]);
      widget.onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).playNext(media);
    if (mounted) showDovoSuccess(context, 'Playing next');
  }

  Future<void> _enqueueLast(MediaRef media) async {
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, [media]);
      widget.onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).addToQueue([media]);
    if (mounted) showDovoSuccess(context, 'Added to queue');
  }

  Future<void> _rename() async {
    final renamed = await promptRenameVideoPlaylist(context, ref, _name);
    if (renamed == null || !mounted) return;
    setState(() => _name = renamed);
    widget.onRenamed(renamed);
  }

  Future<void> _delete() async {
    final name = _name;
    if (!await confirmDeleteVideoPlaylist(context, name) || !mounted) return;
    setState(() => _closing = true);
    await ref.read(libraryControllerProvider.notifier).deleteVideoPlaylist(name);
    if (!mounted) return;
    widget.onBack();
  }

  Future<void> _move(List<MediaRef> items, int from, int to) async {
    if (to == from) return;
    final reordered = List.of(items);
    reordered.insert(to, reordered.removeAt(from));
    setState(() {
      _optimisticOrder = reordered;
      _pendingMoves++;
    });
    try {
      await ref.read(libraryControllerProvider.notifier).moveVideoPlaylistItem(_name, from, to);
    } finally {
      if (mounted) {
        setState(() {
          if (--_pendingMoves == 0) _optimisticOrder = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(libraryControllerProvider.select((s) => s.recent));
    final watched = ref.watch(videoPlaylistItemsProvider(_name));
    if (watched != null) _lastItems = watched;
    final items = _optimisticOrder ?? watched ?? (_closing ? _lastItems : null);

    return DovoRefreshOnReturn(
      onReturn: () => ref.read(libraryControllerProvider.notifier).refresh(),
      child: Scaffold(
        backgroundColor: DovoColors.background,
        body: DovoLibraryFrame(
          topBar: DovoLibraryTopBar(
            title: _name,
            subtitle: items == null ? 'Video Playlist' : 'Video Playlist · ${formatCount(items.length, 'video')}',
            onBack: widget.onBack,
            actions: [
              if (items != null)
                DovoMenuIconTrigger(
                  icon: DovoIcons.more,
                  tooltip: 'Video Playlist options',
                  entries: [
                    DovoMenuItem(label: 'Add videos', icon: DovoIcons.videos, onTap: _addVideos),
                    DovoMenuItem(label: 'Add link', icon: DovoIcons.link, onTap: _addLink),
                    const DovoMenuDivider(),
                    DovoMenuItem(label: 'Rename', icon: DovoIcons.edit, onTap: _rename),
                    DovoMenuItem(
                      label: 'Delete Video Playlist',
                      icon: DovoIcons.delete,
                      destructive: true,
                      onTap: _delete,
                    ),
                  ],
                ),
            ],
          ),
          body: items == null || items.isEmpty
              // States that don't scroll sit below the frame's header (the body runs up under it).
              ? SafeArea(bottom: false, child: _body(context, items))
              : _body(context, items),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, List<MediaRef>? items) {
    if (items == null) {
      return DovoEmptyState(
        icon: DovoIcons.videoPlaylistRemove,
        title: 'Video Playlist not found',
        message: 'It may have been renamed or deleted.',
        actions: [DovoButton.secondary(label: 'Go back', icon: DovoIcons.back, onPressed: widget.onBack)],
      );
    }
    if (items.isEmpty) {
      return DovoEmptyState(
        icon: DovoIcons.videoPlaylist,
        title: 'This Video Playlist is empty',
        message: 'Add videos from Dovo or paste a link to a stream.',
        actions: [
          DovoButton.primary(label: 'Add videos', icon: DovoIcons.videos, onPressed: _addVideos),
          DovoButton.secondary(label: 'Add link', icon: DovoIcons.link, onPressed: _addLink),
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        return ReorderableListView.builder(
          buildDefaultDragHandles: false,
          padding: insets.copyWith(
            top: MediaQuery.paddingOf(context).top + dovoInnerTopInset,
            bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
          ),
          header: _VideoPlaylistHeader(
            count: items.length,
            onPlay: () => _playAll(items),
            onShuffle: () => _playAll(items, shuffle: true),
          ),
          itemCount: items.length,
          onReorderItem: (from, to) => _move(items, from, to),
          proxyDecorator: (child, index, animation) => AnimatedBuilder(
            animation: animation,
            builder: (context, _) {
              final t = Curves.easeOutCubic.transform(animation.value);
              return Transform.scale(
                scale: 1 + 0.02 * t,
                child: Material(
                  type: MaterialType.transparency,
                  child: DovoSurface(
                    color: DovoColors.surfaceElevated,
                    borderRadius: DovoRadius.mdAll,
                    shadow: DovoShadow.soft,
                    child: DovoGroupScope(corners: DovoRadius.mdAll, divided: false, child: _row(items, index)),
                  ),
                ),
              );
            },
          ),
          // One grouped card like the Home's Recents: rounded at the list's first and last rows,
          // dividers between, each row hold-to-drag to reorder without a dedicated drag icon.
          itemBuilder: (context, index) {
            final corners = DovoGroupScope.cornersAt(index, items.length, radius: DovoRadius.controlAll);
            return KeyedSubtree(
              key: ValueKey(items[index].pathOrUri),
              child: ReorderableDelayedDragStartListener(
                index: index,
                child: ClipRRect(
                  borderRadius: corners,
                  child: ColoredBox(
                    color: DovoColors.surface,
                    child: DovoGroupScope(corners: corners, divided: index > 0, child: _row(items, index)),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _row(List<MediaRef> items, int index) {
    final rawMedia = items[index];
    return Consumer(
      builder: (context, ref, _) {
        final store = ref.watch(libraryStoreProvider);
        if (store != null) ref.watch(libraryRevisionProvider);
        final repo = ref.watch(libraryRepositoryProvider);
        final entry = resolveFileEntryForMedia(store, repo, rawMedia);
        final liveEntry = entry != null && !entry.isTrashed ? entry : null;
        final media = (liveEntry != null && store != null)
            ? _resolveItem(rawMedia)
            : rawMedia;
        if (media.isRemote) {
          ref.watch(linkSaveControllerProvider.select((saves) => saves[media.pathOrUri]));
        }
        final exists = LibraryRepository.mediaExists(media);
        final stored = ref.read(libraryControllerProvider.notifier).resumeInfoFor(media);
        final resume = watchMediaResume(ref, media, exists: exists, stored: stored);
        final progress = exists ? resume?.progressWithFallback(media.duration) : null;
        final fileItem = liveEntry != null
            ? mediaItemOfLibraryEntry(liveEntry, media.pathOrUri)
            : (!media.isRemote && exists ? localVideoItemOfMedia(media) : null);
        final port = ref.watch(fileOutPortProvider);
        final canWifiShare = fileItem != null && wifiShareOffered(ref) && wifiShareKindOf(fileItem) != null;

        final thumb = homeLocalMediaThumbnail(
          media,
          idPrefix: 'playlist',
          fallbackIcon: mediaIcon(media),
          fallbackIconSize: DovoIconSizes.lg,
          entryId: liveEntry?.id.value,
          modifiedAt: liveEntry?.modifiedAt,
          resumeFrame: ref.watch(resumeFrameStoreProvider)?.lookup(media.pathOrUri),
        );
        return DovoLibraryRow(
          leading: thumb == null
              ? DovoIconTile(mediaIcon(media))
              : SizedBox.square(
                  dimension: 40,
                  child: ClipRRect(borderRadius: DovoRadius.smAll, child: thumb),
                ),
          title: media.title,
          titleMaxLines: 1,
          badge: episodeLabel(media),
          subtitle: mediaSubtitle(media, resume, exists: exists, fallback: parentFolderName(media.pathOrUri)),
          dimmed: !exists,
          onTap: () => _playFrom(items, index),
          trailing: Builder(builder: (rowContext) {
            return DovoMediaMoreButton(
              progress: progress,
              entries: [
                DovoMenuItem(
                  label: 'Play from here',
                  icon: DovoIcons.play,
                  enabled: exists,
                  onTap: () => _playFrom(items, index),
                ),
                DovoMenuItem(
                  label: 'Play next',
                  icon: DovoIcons.playNext,
                  enabled: exists,
                  onTap: () => _enqueueNext(media),
                ),
                DovoMenuItem(
                  label: 'Add to queue',
                  icon: DovoIcons.addToQueue,
                  enabled: exists,
                  onTap: () => _enqueueLast(media),
                ),
                if (exists && progress != null && progress > 0)
                  DovoMenuItem(
                    label: 'Clear watch progress',
                    icon: DovoIcons.replay,
                    onTap: () => ref.read(libraryControllerProvider.notifier).clearWatchProgress(media),
                  ),
                const DovoMenuDivider(),
                if (liveEntry != null && fileItem != null) ...[
                  DovoMenuItem(
                    label: liveEntry.isFavourite ? 'Remove from favourites' : 'Add to favourites',
                    icon: liveEntry.isFavourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
                    onTap: () => unawaited(runFileAction(context, ref, FileAction.favourite, [fileItem])),
                  ),
                  if (canWifiShare)
                    DovoMenuItem(
                      label: WifiShareLabels.share,
                      icon: DovoIcons.network,
                      onTap: () => unawaited(shareOnWifi(context, ref, [fileItem])),
                    ),
                  DovoMenuItem(
                    label: 'File info',
                    icon: DovoIcons.info,
                    onTap: () => unawaited(showFileInfoSheet(context, ref, fileItem)),
                  ),
                  DovoMenuItem(
                    label: 'More actions…',
                    icon: DovoIcons.more,
                    onTap: () => unawaited(showFileActionsMenu(context, ref, fileItem, anchor: anchorOf(rowContext))),
                  ),
                ] else if (fileItem != null) ...[
                  DovoMenuItem(
                    label: 'File info',
                    icon: DovoIcons.info,
                    onTap: () => unawaited(showFileInfoSheet(context, ref, fileItem)),
                  ),
                  if (port != null && port.capabilities.canShare)
                    DovoMenuItem(
                      label: 'Share',
                      icon: DovoIcons.share,
                      onTap: () => unawaited(runFileAction(context, ref, FileAction.share, [fileItem], anchor: anchorOf(rowContext))),
                    ),
                ] else if (media.isRemote) ...[
                  ...linkSaveMenuEntries(context, ref, media, requireKnownLength: false),
                  DovoMenuItem(
                    label: 'Copy link',
                    icon: DovoIcons.copy,
                    onTap: () async {
                      await Clipboard.setData(ClipboardData(text: media.pathOrUri));
                      if (context.mounted) showDovoSuccess(context, 'Link copied');
                    },
                  ),
                ],
                const DovoMenuDivider(),
                DovoMenuItem(
                  label: 'Remove from Video Playlist',
                  icon: DovoIcons.removeCircle,
                  destructive: true,
                  onTap: () => ref.read(libraryControllerProvider.notifier).removeFromVideoPlaylist(_name, index),
                ),
              ],
            );
          }),
        );
      },
    );
  }
}

class _VideoPlaylistHeader extends StatelessWidget {
  const _VideoPlaylistHeader({
    required this.count,
    required this.onPlay,
    required this.onShuffle,
  });

  final int count;
  final VoidCallback onPlay;
  final VoidCallback onShuffle;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DovoButtonBar(
                    children: [
                      DovoButton.primary(label: 'Play', icon: DovoIcons.play, onPressed: onPlay),
                      DovoButton.secondary(
                        label: 'Shuffle',
                        icon: DovoIcons.shuffle,
                        onPressed: count > 1 ? onShuffle : null,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
