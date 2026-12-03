import 'dart:async';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart' show FileAction, MediaItem;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../controllers/providers.dart';
import '../../player/link_save.dart' show linkSaveControllerProvider, linkSaveMenuEntries;
import '../../player/resume_frames.dart';
import '../../share/wifi_share_entries.dart' show wifiShareOffered;
import '../../share/wifi_share_items.dart' show wifiShareKindOf;
import '../../share/wifi_share_sheets.dart' show WifiShareLabels, shareOnWifi;
import '../add_to_video_playlist_sheet.dart';
import '../file_actions/file_action_providers.dart' show fileOutPortProvider;
import '../file_actions/file_action_runner.dart' show anchorOf, runFileAction;
import '../file_actions/file_action_sheets.dart' show showFileActionsMenu, showFileInfoSheet;
import '../file_actions/library_entry_media_item.dart'
    show localVideoItemOfMedia, mediaItemOfLibraryEntry, resolveFileEntryForMedia;
import '../files/library_store_providers.dart' show libraryRevisionProvider, libraryStoreProvider;
import '../filters/entry_widgets.dart' show LibrarySelectedFrame;
import '../library_actions.dart' show dovoPlayItems, showDovoSuccess;
import '../library_controller.dart' show LibraryRecentItem;
import '../library_format.dart';
import '../library_providers.dart';
import '../library_widgets.dart';
import '../media_links.dart' show isOutsideFile;
import '../selection/selection_bar.dart' show selectionCountLabel;
import '../selection/selection_gestures.dart' show SelectionCheckMark;
import 'home_destination_screen.dart';
import 'home_grid.dart' show homeAdaptiveColumns, homeSliverCardGrid;
import 'home_media_card.dart';
import 'home_resume_frame.dart';
import 'home_tab_host.dart' show homeTabTopInset;

/// Whether [item]'s file can still be played; a file that is gone shows a toast and, outside the
/// library, loses its links (owner rule 2026-12-03).
bool _playable(BuildContext context, WidgetRef ref, LibraryRecentItem item) {
  if (LibraryRepository.mediaExists(item.media)) return true;
  if (isOutsideFile(item.media)) {
    unawaited(ref.read(libraryControllerProvider.notifier).forgetMedia({item.media.pathOrUri}));
  }
  DovoToast.show(
    context,
    "This file isn't available anymore. It may have been moved or deleted.",
    kind: DovoToastKind.error,
    icon: DovoIcons.error,
  );
  return false;
}

/// Plays [item] via [onPlay] (see [_playable]).
void playContinueWatchingItem(
  BuildContext context,
  WidgetRef ref,
  LibraryRecentItem item,
  ValueChanged<List<MediaRef>> onPlay,
) {
  if (_playable(context, ref, item)) onPlay([item.media]);
}

/// Asks for confirmation and clears Continue watching history cleanly without deleting library
/// or playlist watch progress.
Future<bool> confirmClearContinueWatching(BuildContext context, WidgetRef ref) async {
  final confirmed = await showDovoConfirm(
    context,
    title: 'Clear Continue watching',
    message: 'Continue watching will be cleared. Your watch progress inside Library and Video Playlists stays.',
    confirmLabel: 'Clear',
    destructive: true,
    icon: DovoIcons.history,
  );
  if (!confirmed) return false;
  await ref.read(libraryControllerProvider.notifier).clearHistory();
  return true;
}

/// One Continue watching media card shared between Home overview and the Continue watching screen.
class ContinueWatchingCard extends ConsumerWidget {
  /// Builds a card for [item]. In selection mode ([selecting]), tapping invokes [onToggleSelect]
  /// and trailing shows [SelectionCheckMark].
  const ContinueWatchingCard({
    super.key,
    required this.item,
    required this.frames,
    required this.onPlay,
    required this.onOpenPlayer,
    this.selecting = false,
    this.selectionOrder,
    this.onToggleSelect,
    this.onLongPressSelect,
  });

  final LibraryRecentItem item;
  final ResumeFrameStore? frames;
  final ValueChanged<List<MediaRef>> onPlay;
  final VoidCallback onOpenPlayer;
  final bool selecting;
  final int? selectionOrder;
  final VoidCallback? onToggleSelect;
  final VoidCallback? onLongPressSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final media = item.media;
    final thumbnail = homeRecentPicture(
      frame: frames?.lookup(media.pathOrUri),
      library: homeLocalMediaThumbnail(media, idPrefix: 'recent'),
      icon: mediaIcon(media),
    );
    final resume = watchMediaResume(ref, media, stored: item.resume);
    final resumeLength = resume?.duration ?? Duration.zero;
    final length = resumeLength > Duration.zero ? resumeLength : media.duration;
    final progress = resume?.progressWithFallback(media.duration);
    final picture = selectionOrder == null
        ? thumbnail
        : Stack(
            fit: StackFit.expand,
            children: [
              if (thumbnail != null) thumbnail else HomeMediaPlaceholder(icon: mediaIcon(media)),
              const LibrarySelectedFrame(),
            ],
          );

    final card = HomeMediaCard(
      icon: mediaIcon(media),
      thumbnail: picture,
      // With a thumbnail, no play triangle on top, like the Videos tab (it would also sit on the
      // placeholder icon until the frame is ready).
      showPlay: thumbnail == null && selectionOrder == null,
      title: media.title,
      badge: episodeLabel(media),
      subtitle: mediaSubtitle(media, resume, exists: true, fallback: parentFolderName(media.pathOrUri)),
      duration: length > Duration.zero ? formatClock(length) : null,
      onTap: selecting ? onToggleSelect : () => playContinueWatchingItem(context, ref, item, onPlay),
      trailing: selecting
          ? SizedBox(width: 40, height: 40, child: Center(child: SelectionCheckMark(order: selectionOrder)))
          : _ContinueWatchingCardMenu(
              item: item,
              progress: progress,
              onPlay: onPlay,
              onOpenPlayer: onOpenPlayer,
            ),
    );

    if (!selecting && onLongPressSelect != null) {
      return GestureDetector(
        onLongPress: onLongPressSelect,
        child: card,
      );
    }
    return card;
  }
}

class _ContinueWatchingCardMenu extends ConsumerWidget {
  const _ContinueWatchingCardMenu({
    required this.item,
    required this.progress,
    required this.onPlay,
    required this.onOpenPlayer,
  });

  final LibraryRecentItem item;
  final double? progress;
  final ValueChanged<List<MediaRef>> onPlay;
  final VoidCallback onOpenPlayer;

  Future<void> _enqueueNext(BuildContext context, WidgetRef ref, MediaRef media) async {
    if (!_playable(context, ref, item)) return;
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, [media]);
      onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).playNext(media);
    if (context.mounted) showDovoSuccess(context, 'Playing next');
  }

  Future<void> _enqueueLast(BuildContext context, WidgetRef ref, MediaRef media) async {
    if (!_playable(context, ref, item)) return;
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, [media]);
      onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).addToQueue([media]);
    if (context.mounted) showDovoSuccess(context, 'Added to queue');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rawMedia = item.media;
    final store = ref.watch(libraryStoreProvider);
    if (store != null) ref.watch(libraryRevisionProvider);
    final repo = ref.watch(libraryRepositoryProvider);
    final entry = resolveFileEntryForMedia(store, repo, rawMedia);
    final liveEntry = entry != null && !entry.isTrashed ? entry : null;
    final media = (liveEntry != null && store != null)
        ? (() {
            final livePath = store.paths.entryFile(liveEntry.id, liveEntry.displayName);
            final resolved = LibraryRepository.mediaRefForFile(livePath);
            return rawMedia.duration == Duration.zero ? resolved : resolved.copyWith(duration: rawMedia.duration);
          })()
        : rawMedia;
    final fileItem = liveEntry != null && store != null
        ? mediaItemOfLibraryEntry(liveEntry, store.paths.entryFile(liveEntry.id, liveEntry.displayName))
        : (!media.isRemote ? localVideoItemOfMedia(media) : null);
    final port = ref.watch(fileOutPortProvider);
    final canWifiShare = fileItem != null && wifiShareOffered(ref) && wifiShareKindOf(fileItem) != null;
    final linkEntries = media.isRemote
        ? (() {
            ref.watch(linkSaveControllerProvider.select((saves) => saves[media.pathOrUri]));
            return linkSaveMenuEntries(context, ref, media);
          })()
        : const <DovoMenuEntry>[];

    return Builder(
      builder: (rowContext) => DovoMediaMoreButton(
        progress: progress,
        entries: [
          DovoMenuItem(
            label: 'Play',
            icon: DovoIcons.play,
            onTap: () => playContinueWatchingItem(context, ref, item, onPlay),
          ),
          DovoMenuItem(
            label: 'Play next',
            icon: DovoIcons.playNext,
            onTap: () => unawaited(_enqueueNext(context, ref, media)),
          ),
          DovoMenuItem(
            label: 'Add to queue',
            icon: DovoIcons.addToQueue,
            onTap: () => unawaited(_enqueueLast(context, ref, media)),
          ),
          DovoMenuItem(
            label: 'Add to Video Playlist…',
            icon: DovoIcons.videoPlaylistAdd,
            onTap: () => showDovoAddToVideoPlaylistSheet(context, [media]),
          ),
          if (progress != null && progress! > 0)
            DovoMenuItem(
              label: 'Clear watch progress',
              icon: DovoIcons.replay,
              onTap: () => ref.read(libraryControllerProvider.notifier).clearWatchProgress(rawMedia),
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
            if (port != null && port.capabilities.canShare)
              DovoMenuItem(
                label: 'Share',
                icon: DovoIcons.share,
                onTap: () => unawaited(runFileAction(context, ref, FileAction.share, [fileItem], anchor: anchorOf(rowContext))),
              ),
          ] else if (media.isRemote) ...[
            ...linkEntries,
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
            label: 'Remove from history',
            icon: DovoIcons.removeCircle,
            destructive: true,
            onTap: () => ref.read(libraryControllerProvider.notifier).removeFromHistory(rawMedia),
          ),
        ],
      ),
    );
  }
}

/// Full-screen Continue watching list pushed from Home -> Continue watching -> See all.
/// Supports browsing all entries in a grid, clearing all history, or multi-select removal.
class ContinueWatchingBody extends ConsumerStatefulWidget {
  const ContinueWatchingBody({
    super.key,
    required this.onPlay,
    required this.onOpenPlayer,
  });

  final ValueChanged<List<MediaRef>> onPlay;
  final VoidCallback onOpenPlayer;

  @override
  ConsumerState<ContinueWatchingBody> createState() => _ContinueWatchingBodyState();
}

class _ContinueWatchingBodyState extends ConsumerState<ContinueWatchingBody> {
  bool _selecting = false;
  final List<String> _selectedKeys = [];
  String? _lastTopBarSignature;
  double _selectionBarHeight = 0;

  void _onSelectionBarSize(Size size) {
    if ((size.height - _selectionBarHeight).abs() < 0.5) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _selectionBarHeight = size.height);
    });
  }

  void _enterSelection([String? initialKey]) {
    setState(() {
      _selecting = true;
      _selectedKeys.clear();
      if (initialKey != null) _selectedKeys.add(initialKey);
    });
  }

  void _exitSelection() {
    if (!_selecting && _selectedKeys.isEmpty) return;
    setState(() {
      _selecting = false;
      _selectedKeys.clear();
    });
  }

  void _toggleSelected(String key) {
    setState(() {
      if (!_selectedKeys.remove(key)) _selectedKeys.add(key);
    });
  }

  void _toggleSelectAll(List<LibraryRecentItem> recent) {
    final allKeys = [for (final item in recent) item.media.pathOrUri];
    setState(() {
      if (_selectedKeys.length == allKeys.length) {
        _selectedKeys.clear();
      } else {
        _selectedKeys
          ..clear()
          ..addAll(allKeys);
      }
    });
  }

  Future<void> _clearAll() async {
    await confirmClearContinueWatching(context, ref);
  }

  List<LibraryRecentItem> _selectedItemsInOrder(List<LibraryRecentItem> recent) {
    if (_selectedKeys.isEmpty) return const [];
    final byKey = {for (final item in recent) item.media.pathOrUri: item};
    return [for (final key in _selectedKeys) if (byKey[key] case final item?) item];
  }

  MediaRef _resolveMedia(MediaRef raw) {
    final store = ref.read(libraryStoreProvider);
    final repo = ref.read(libraryRepositoryProvider);
    final entry = resolveFileEntryForMedia(store, repo, raw);
    if (entry != null && !entry.isTrashed && store != null) {
      final resolved = LibraryRepository.mediaRefForFile(store.paths.entryFile(entry.id, entry.displayName));
      return raw.duration == Duration.zero ? resolved : resolved.copyWith(duration: raw.duration);
    }
    return raw;
  }

  Future<void> _enqueueSelectedNext(List<MediaRef> playable) async {
    if (playable.isEmpty) return;
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, playable);
      _exitSelection();
      widget.onOpenPlayer();
      return;
    }
    final queue = ref.read(queueControllerProvider.notifier);
    for (final m in playable.reversed) {
      await queue.playNext(m);
    }
    if (!mounted) return;
    _exitSelection();
    showDovoSuccess(context, playable.length == 1 ? 'Playing next' : 'Playing ${playable.length} items next');
  }

  Future<void> _enqueueSelectedLast(List<MediaRef> playable) async {
    if (playable.isEmpty) return;
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, playable);
      _exitSelection();
      widget.onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).addToQueue(playable);
    if (!mounted) return;
    _exitSelection();
    showDovoSuccess(context, playable.length == 1 ? 'Added to queue' : 'Added ${playable.length} items to queue');
  }

  Future<void> _clearProgressSelected(List<MediaRef> items) async {
    if (items.isEmpty) return;
    final ctrl = ref.read(libraryControllerProvider.notifier);
    for (final media in items) {
      await ctrl.clearWatchProgress(media);
    }
    if (!mounted) return;
    _exitSelection();
    showDovoSuccess(
      context,
      items.length == 1 ? 'Watch progress cleared' : 'Cleared watch progress for ${items.length} items',
    );
  }

  Future<void> _removeSelected(List<LibraryRecentItem> recent) async {
    final selected = _selectedItemsInOrder(recent);
    if (selected.isEmpty) return;
    final toRemove = [for (final item in selected) item.media];
    final count = toRemove.length;
    await ref.read(libraryControllerProvider.notifier).removeMultipleFromHistory(toRemove);
    if (!mounted) return;
    _exitSelection();
    showDovoSuccess(
      context,
      count == 1 ? 'Removed from Continue watching' : 'Removed $count items from Continue watching',
    );
  }

  List<List<_ContinueWatchingBarAction>> _selectionGroups(
    BuildContext context,
    List<LibraryRecentItem> recent,
  ) {
    final selected = _selectedItemsInOrder(recent);
    if (selected.isEmpty) return const [];

    final store = ref.watch(libraryStoreProvider);
    if (store != null) ref.watch(libraryRevisionProvider);
    final repo = ref.read(libraryRepositoryProvider);
    final port = ref.watch(fileOutPortProvider);
    final offerWifi = wifiShareOffered(ref);

    final resolvedAll = <MediaRef>[];
    final playable = <MediaRef>[];
    final withProgress = <MediaRef>[];
    final localFileItems = <MediaItem>[];
    final libraryFileItems = <MediaItem>[];
    final wifiItems = <MediaItem>[];
    var allFavourite = true;

    for (final item in selected) {
      final raw = item.media;
      final resolved = _resolveMedia(raw);
      resolvedAll.add(resolved);
      final exists = LibraryRepository.mediaExists(resolved);
      if (exists) playable.add(resolved);
      final progress = item.resume?.progressWithFallback(raw.duration);
      if (progress != null && progress > 0) withProgress.add(raw);

      final entry = resolveFileEntryForMedia(store, repo, raw);
      final liveEntry = entry != null && !entry.isTrashed ? entry : null;
      MediaItem? fileItem;
      if (liveEntry != null && store != null) {
        fileItem = mediaItemOfLibraryEntry(liveEntry, store.paths.entryFile(liveEntry.id, liveEntry.displayName));
        libraryFileItems.add(fileItem);
        localFileItems.add(fileItem);
        if (!liveEntry.isFavourite) allFavourite = false;
      } else if (!resolved.isRemote && exists) {
        fileItem = localVideoItemOfMedia(resolved);
        localFileItems.add(fileItem);
      }
      if (offerWifi && fileItem != null && wifiShareKindOf(fileItem) != null) {
        wifiItems.add(fileItem);
      }
    }

    final playbackGroup = <_ContinueWatchingBarAction>[
      if (playable.isNotEmpty) ...[
        _ContinueWatchingBarAction(
          id: 'play',
          label: 'Play',
          icon: DovoIcons.play,
          onPressed: () {
            widget.onPlay(playable);
            _exitSelection();
          },
        ),
        _ContinueWatchingBarAction(
          id: 'play-next',
          label: 'Play next',
          icon: DovoIcons.playNext,
          onPressed: () => unawaited(_enqueueSelectedNext(playable)),
        ),
        _ContinueWatchingBarAction(
          id: 'queue',
          label: 'Add to queue',
          icon: DovoIcons.addToQueue,
          onPressed: () => unawaited(_enqueueSelectedLast(playable)),
        ),
      ],
      _ContinueWatchingBarAction(
        id: 'playlist',
        label: 'Add to playlist…',
        icon: DovoIcons.videoPlaylistAdd,
        onPressed: () {
          unawaited(showDovoAddToVideoPlaylistSheet(context, resolvedAll));
          _exitSelection();
        },
      ),
      if (withProgress.isNotEmpty)
        _ContinueWatchingBarAction(
          id: 'clear-progress',
          label: 'Clear progress',
          icon: DovoIcons.replay,
          onPressed: () => unawaited(_clearProgressSelected(withProgress)),
        ),
    ];

    final writableLibrary = libraryFileItems.isNotEmpty && store != null && !store.readOnly;
    final fileGroup = <_ContinueWatchingBarAction>[
      if (wifiItems.isNotEmpty)
        _ContinueWatchingBarAction(
          id: 'wifi-share',
          label: WifiShareLabels.share,
          icon: DovoIcons.network,
          onPressed: () {
            unawaited(shareOnWifi(context, ref, wifiItems, title: 'Continue watching'));
            _exitSelection();
          },
        ),
      if (port != null && port.capabilities.canShare && localFileItems.isNotEmpty)
        _ContinueWatchingBarAction(
          id: 'share',
          label: 'Share',
          icon: DovoIcons.share,
          onPressed: () {
            unawaited(runFileAction(context, ref, FileAction.share, localFileItems, anchor: anchorOf(context)));
            _exitSelection();
          },
        ),
      if (libraryFileItems.isNotEmpty)
        _ContinueWatchingBarAction(
          id: 'favourite',
          label: allFavourite ? 'Unfavourite' : 'Favourite',
          icon: allFavourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
          onPressed: () {
            unawaited(runFileAction(context, ref, FileAction.favourite, libraryFileItems));
            _exitSelection();
          },
        ),
      if (writableLibrary) ...[
        _ContinueWatchingBarAction(
          id: 'move',
          label: 'Move to…',
          icon: DovoIcons.move,
          onPressed: () {
            unawaited(runFileAction(context, ref, FileAction.moveTo, libraryFileItems));
            _exitSelection();
          },
        ),
        _ContinueWatchingBarAction(
          id: 'copy',
          label: 'Copy to…',
          icon: DovoIcons.copy,
          onPressed: () {
            unawaited(runFileAction(context, ref, FileAction.copyTo, libraryFileItems));
            _exitSelection();
          },
        ),
      ],
    ];

    final historyGroup = <_ContinueWatchingBarAction>[
      _ContinueWatchingBarAction(
        id: 'remove',
        key: const ValueKey('continue-watching-selection-remove'),
        label: 'Remove',
        icon: DovoIcons.removeCircle,
        onPressed: () => unawaited(_removeSelected(recent)),
      ),
    ];

    return [
      if (playbackGroup.isNotEmpty) playbackGroup,
      if (fileGroup.isNotEmpty) fileGroup,
      historyGroup,
    ];
  }

  void _syncTopBar(ValueNotifier<HomeDestinationTopBarData?>? scope, String signature, HomeDestinationTopBarData data) {
    if (scope == null || _lastTopBarSignature == signature) return;
    _lastTopBarSignature = signature;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _lastTopBarSignature != signature) return;
      scope.value = data;
    });
  }

  @override
  Widget build(BuildContext context) {
    final recent = ref.watch(libraryControllerProvider.select((s) => s.recent));
    final frames = ref.watch(resumeFrameStoreProvider);
    final activeKeys = {for (final item in recent) item.media.pathOrUri};
    _selectedKeys.removeWhere((k) => !activeKeys.contains(k));
    if (_selecting && recent.isEmpty) {
      _selecting = false;
      _selectedKeys.clear();
    }

    final topBarScope = HomeDestinationTopBarScope.maybeOf(context);
    final subtitle = _selecting
        ? (_selectedKeys.isEmpty ? 'Select items' : selectionCountLabel(_selectedKeys.length))
        : (recent.isEmpty ? 'Your watch history' : formatCount(recent.length, 'item'));
    final selectingAll = recent.isNotEmpty && _selectedKeys.length == recent.length;
    _syncTopBar(
      topBarScope,
      'cw|$_selecting|${recent.length}|${_selectedKeys.length}',
      HomeDestinationTopBarData(
        title: 'Continue watching',
        subtitle: subtitle,
        onBack: _selecting ? _exitSelection : null,
        actions: _selecting && recent.isNotEmpty
            ? [
                DovoButton.text(
                  key: const ValueKey('continue-watching-select-all'),
                  label: selectingAll ? 'Deselect all' : 'Select all',
                  size: DovoButtonSize.sm,
                  onPressed: () => _toggleSelectAll(recent),
                ),
                DovoButton.text(
                  key: const ValueKey('continue-watching-select-done'),
                  label: 'Done',
                  size: DovoButtonSize.sm,
                  onPressed: _exitSelection,
                ),
              ]
            : recent.isNotEmpty
                ? [
                    DovoMenuIconTrigger(
                      key: const ValueKey('continue-watching-top-menu'),
                      icon: DovoIcons.more,
                      tooltip: 'Continue watching options',
                      entries: [
                        DovoMenuItem(
                          label: 'Select',
                          icon: DovoIcons.selectAll,
                          onTap: () => _enterSelection(),
                        ),
                        DovoMenuItem(
                          label: 'Clear all',
                          icon: DovoIcons.delete,
                          destructive: true,
                          onTap: () => unawaited(_clearAll()),
                        ),
                      ],
                    ),
                  ]
                : const [],
      ),
    );

    final body = recent.isEmpty
        ? LayoutBuilder(
            builder: (context, constraints) {
              final insets = dovoLibraryInsets(constraints.maxWidth);
              return CustomScrollView(
                key: const PageStorageKey('continue-watching-empty'),
                slivers: [
                  const DovoFrameTopInsetSliver(),
                  SliverPadding(
                    padding: insets.copyWith(
                      top: homeTabTopInset,
                      bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
                    ),
                    sliver: const SliverToBoxAdapter(
                      child: DovoInlineEmpty(
                        icon: DovoIcons.history,
                        title: 'Nothing in Continue watching',
                        message: 'Videos and audio you play appear here so you can pick up where you left off.',
                      ),
                    ),
                  ),
                ],
              );
            },
          )
        : LayoutBuilder(
            builder: (context, constraints) {
              final insets = dovoLibraryInsets(constraints.maxWidth);
              final safeBottom = MediaQuery.paddingOf(context).bottom;
              final effectiveBottom = _selecting && _selectionBarHeight > safeBottom ? _selectionBarHeight : safeBottom;
              final padding = insets.copyWith(
                top: homeTabTopInset,
                bottom: effectiveBottom + DovoSpacing.xxl,
              );
              final width = constraints.maxWidth - padding.horizontal;
              Widget buildGrid(int columns) => homeSliverCardGrid(
                    key: const ValueKey('continue-watching-grid'),
                    columns: columns,
                    width: width,
                    extent: homeMediaCardExtent,
                    itemCount: recent.length,
                    itemBuilder: (context, index) {
                      final item = recent[index];
                      final key = item.media.pathOrUri;
                      final selectedIndex = _selecting ? _selectedKeys.indexOf(key) : -1;
                      final order = selectedIndex >= 0 ? selectedIndex + 1 : null;
                      return ContinueWatchingCard(
                        key: ValueKey('continue-watching-item-$key'),
                        item: item,
                        frames: frames,
                        onPlay: widget.onPlay,
                        onOpenPlayer: widget.onOpenPlayer,
                        selecting: _selecting,
                        selectionOrder: order,
                        onToggleSelect: () => _toggleSelected(key),
                        onLongPressSelect: () => _enterSelection(key),
                      );
                    },
                  );
              final columns = homeAdaptiveColumns(width);
              return CustomScrollView(
                key: const PageStorageKey('continue-watching-scroll'),
                slivers: [
                  const DovoFrameTopInsetSliver(),
                  SliverPadding(
                    padding: padding,
                    sliver: frames == null
                        ? buildGrid(columns)
                        : ValueListenableBuilder<int>(
                            valueListenable: frames.changes,
                            builder: (context, _, __) => buildGrid(columns),
                          ),
                  ),
                ],
              );
            },
          );

    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _exitSelection();
      },
      child: CallbackShortcuts(
        bindings: {
          if (_selecting) const SingleActivator(LogicalKeyboardKey.escape): _exitSelection,
        },
        child: Stack(
          children: [
            Positioned.fill(child: body),
            if (_selecting && recent.isNotEmpty)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _ContinueWatchingBarSizeReporter(
                  onSize: _onSelectionBarSize,
                  child: _ContinueWatchingSelectionBar(
                    selectedCount: _selectedKeys.length,
                    onClear: _exitSelection,
                    groups: _selectionGroups(context, recent),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class _ContinueWatchingBarAction {
  const _ContinueWatchingBarAction({
    required this.id,
    this.key,
    required this.label,
    required this.icon,
    required this.onPressed,
  });

  final String id;
  final Key? key;
  final String label;
  final DovoIconData icon;
  final VoidCallback onPressed;
}

class _ContinueWatchingSelectionBar extends StatelessWidget {
  const _ContinueWatchingSelectionBar({
    required this.selectedCount,
    required this.onClear,
    required this.groups,
  });

  final int selectedCount;
  final VoidCallback onClear;
  final List<List<_ContinueWatchingBarAction>> groups;

  @override
  Widget build(BuildContext context) {
    final hasActions = groups.isNotEmpty;
    return DovoBottomChrome(
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        label: 'Continue watching selection',
        child: DovoKeyboardSkirt(
          color: DovoColors.surface,
          child: DecoratedBox(
            key: const ValueKey('continue-watching-selection-bar'),
            decoration: const BoxDecoration(
              color: DovoColors.surface,
              border: Border(top: BorderSide(color: DovoColors.hairline, width: DovoBorders.width)),
            ),
            child: SafeArea(
              top: false,
              left: false,
              right: false,
              child: Padding(
                padding: EdgeInsets.only(
                  top: DovoSpacing.xs,
                  bottom: hasActions ? DovoSpacing.md : DovoSpacing.sm,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                      child: Row(
                        children: [
                          DovoIconButton(
                            key: const ValueKey('continue-watching-selection-clear'),
                            icon: DovoIcons.close,
                            semanticLabel: 'Cancel selection',
                            tooltip: 'Cancel selection',
                            onPressed: onClear,
                          ),
                          const SizedBox(width: DovoSpacing.xs),
                          Expanded(
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                selectedCount == 0 ? 'Tap items to select' : selectionCountLabel(selectedCount),
                                key: const ValueKey('continue-watching-selection-count'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: DovoTextStyles.label.copyWith(
                                  color: DovoColors.foregroundOn(DovoColors.surface),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (hasActions) ...[
                      const SizedBox(height: DovoSpacing.xs),
                      SingleChildScrollView(
                        key: const ValueKey('continue-watching-selection-actions'),
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md),
                        child: Row(
                          children: [
                            for (final (i, group) in groups.indexed) ...[
                              if (i > 0)
                                Container(
                                  width: 1,
                                  height: 24,
                                  margin: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                                  color: DovoColors.border,
                                ),
                              for (final action in group)
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
                                  child: DovoButton.secondary(
                                    key: action.key ?? ValueKey('continue-watching-selection-${action.id}'),
                                    label: action.label,
                                    icon: action.icon,
                                    onPressed: action.onPressed,
                                  ),
                                ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ContinueWatchingBarSizeReporter extends SingleChildRenderObjectWidget {
  const _ContinueWatchingBarSizeReporter({required this.onSize, super.child});

  final ValueChanged<Size> onSize;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderContinueWatchingBarSizeReporter(onSize);

  @override
  void updateRenderObject(BuildContext context, _RenderContinueWatchingBarSizeReporter renderObject) =>
      renderObject.onSize = onSize;
}

class _RenderContinueWatchingBarSizeReporter extends RenderProxyBox {
  _RenderContinueWatchingBarSizeReporter(this.onSize);

  ValueChanged<Size> onSize;
  Size? _last;

  @override
  void performLayout() {
    super.performLayout();
    if (_last != size) {
      _last = size;
      onSize(size);
    }
  }
}
