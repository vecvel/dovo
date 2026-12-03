import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData, LogicalKeyboardKey;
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
import 'add_to_video_playlist_sheet.dart' show showDovoAddToVideoPlaylistSheet;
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
import 'media_links.dart' show isOutsideFile;
import 'media_picker.dart';
import 'open_link_dialog.dart';
import 'selection/selection_bar.dart' show SelectionCheckMark, selectionCountLabel;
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
  bool _selecting = false;
  final List<String> _selectedKeys = [];

  @override
  void didUpdateWidget(DovoVideoPlaylistScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name) _name = widget.name;
  }

  void _enterSelection() {
    setState(() {
      _selecting = true;
      _selectedKeys.clear();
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

  void _toggleSelectAll(List<MediaRef> items) {
    setState(() {
      final allKeys = [for (final m in items) m.pathOrUri];
      if (_selectedKeys.length == allKeys.length) {
        _selectedKeys.clear();
      } else {
        _selectedKeys
          ..clear()
          ..addAll(allKeys);
      }
    });
  }

  MediaItem? _fileItemOf(MediaRef rawMedia) {
    final store = ref.read(libraryStoreProvider);
    final repo = ref.read(libraryRepositoryProvider);
    final entry = resolveFileEntryForMedia(store, repo, rawMedia);
    final liveEntry = entry != null && !entry.isTrashed ? entry : null;
    if (liveEntry != null && store != null) {
      return mediaItemOfLibraryEntry(liveEntry, store.paths.entryFile(liveEntry.id, liveEntry.displayName));
    }
    final media = _resolveItem(rawMedia);
    if (!media.isRemote && LibraryRepository.mediaExists(media)) {
      return localVideoItemOfMedia(media);
    }
    return null;
  }

  List<MediaItem> _wifiShareableFor(List<MediaRef> items) {
    final out = <MediaItem>[];
    for (final raw in items) {
      final fileItem = _fileItemOf(raw);
      if (fileItem != null && wifiShareKindOf(fileItem) != null) out.add(fileItem);
    }
    return out;
  }

  Future<void> _shareItemsOnWifi(List<MediaRef> items) async {
    final shareable = _wifiShareableFor(items);
    if (shareable.isEmpty) {
      DovoToast.show(
        context,
        'Only videos stored on this device can be shared on Wi-Fi.',
        icon: DovoIcons.info,
      );
      return;
    }
    await shareOnWifi(context, ref, shareable, title: _name);
  }

  List<MediaRef> _selectedRefsInOrder(List<MediaRef> items) {
    final byKey = {for (final m in items) m.pathOrUri: m};
    return [
      for (final k in _selectedKeys)
        if (byKey.containsKey(k)) byKey[k]!,
    ];
  }

  Future<void> _removeSelected(List<MediaRef> items) async {
    if (_selectedKeys.isEmpty) return;
    final selectedSet = _selectedKeys.toSet();
    final indices = [
      for (var i = items.length - 1; i >= 0; i--)
        if (selectedSet.contains(items[i].pathOrUri)) i,
    ];
    if (indices.isEmpty) return;
    final count = indices.length;
    final notifier = ref.read(libraryControllerProvider.notifier);
    for (final i in indices) {
      await notifier.removeFromVideoPlaylist(_name, i);
    }
    if (!mounted) return;
    _exitSelection();
    showDovoSuccess(context, count == 1 ? 'Removed from $_name' : 'Removed $count videos from $_name');
  }

  Future<void> _enqueueSelectedNext(List<MediaRef> selected) async {
    final playable = [for (final m in selected) _resolveItem(m)].where(LibraryRepository.mediaExists).toList();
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
    showDovoSuccess(context, playable.length == 1 ? 'Playing next' : 'Playing ${playable.length} videos next');
  }

  Future<void> _enqueueSelectedLast(List<MediaRef> selected) async {
    final playable = [for (final m in selected) _resolveItem(m)].where(LibraryRepository.mediaExists).toList();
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
    showDovoSuccess(context, playable.length == 1 ? 'Added to queue' : 'Added ${playable.length} videos to queue');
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
      // A file outside the library that is gone loses its links (owner rule 2026-12-03).
      if (isOutsideFile(items[index])) {
        unawaited(ref.read(libraryControllerProvider.notifier).forgetMedia({items[index].pathOrUri}));
      }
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
          playlistName: _name,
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

    // Prune any selected keys that are no longer in the playlist.
    if (items == null || items.isEmpty) {
      _selectedKeys.clear();
      if (_selecting) _selecting = false;
    } else {
      final validKeys = {for (final m in items) m.pathOrUri};
      _selectedKeys.removeWhere((k) => !validKeys.contains(k));
    }

    final offerWifi = wifiShareOffered(ref);
    final hasWifiItems = items != null && offerWifi && _wifiShareableFor(items).isNotEmpty;
    final selectedRefs = items == null ? const <MediaRef>[] : _selectedRefsInOrder(items);

    return DovoRefreshOnReturn(
      onReturn: () => ref.read(libraryControllerProvider.notifier).refresh(),
      child: PopScope(
        canPop: !_selecting,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _selecting) _exitSelection();
        },
        child: CallbackShortcuts(
          bindings: {
            if (_selecting) const SingleActivator(LogicalKeyboardKey.escape): _exitSelection,
          },
          child: Scaffold(
            backgroundColor: DovoColors.background,
            body: Stack(
              children: [
                DovoLibraryFrame(
                  topBar: DovoLibraryTopBar(
                    title: _name,
                    subtitle: _selecting
                        ? (_selectedKeys.isEmpty ? 'Select videos' : selectionCountLabel(_selectedKeys.length))
                        : (items == null ? 'Video Playlist' : 'Video Playlist · ${formatCount(items.length, 'video')}'),
                    onBack: _selecting ? _exitSelection : widget.onBack,
                    actions: [
                      if (_selecting && items != null) ...[
                        DovoButton.text(
                          key: const ValueKey('playlist-select-all'),
                          label: _selectedKeys.length == items.length ? 'Deselect all' : 'Select all',
                          size: DovoButtonSize.sm,
                          onPressed: () => _toggleSelectAll(items),
                        ),
                        DovoButton.text(
                          key: const ValueKey('playlist-select-done'),
                          label: 'Done',
                          size: DovoButtonSize.sm,
                          onPressed: _exitSelection,
                        ),
                      ] else if (items != null)
                        DovoMenuIconTrigger(
                          key: const ValueKey('playlist-top-menu'),
                          icon: DovoIcons.more,
                          tooltip: 'Video Playlist options',
                          entries: [
                            if (items.isNotEmpty)
                              DovoMenuItem(
                                label: 'Select',
                                icon: DovoIcons.selectAll,
                                onTap: _enterSelection,
                              ),
                            DovoMenuItem(label: 'Add videos', icon: DovoIcons.videos, onTap: _addVideos),
                            DovoMenuItem(label: 'Add link', icon: DovoIcons.link, onTap: _addLink),
                            if (offerWifi)
                              DovoMenuItem(
                                label: WifiShareLabels.share,
                                icon: DovoIcons.network,
                                enabled: hasWifiItems,
                                onTap: () => unawaited(_shareItemsOnWifi(items)),
                              ),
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
                if (_selecting && items != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _PlaylistSelectionBar(
                      playlistName: _name,
                      selectedCount: selectedRefs.length,
                      onClear: _exitSelection,
                      actions: _selectionActions(context, items, selectedRefs),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<_PlaylistBarAction> _selectionActions(
    BuildContext context,
    List<MediaRef> allItems,
    List<MediaRef> selected,
  ) {
    if (selected.isEmpty) return const [];
    final store = ref.read(libraryStoreProvider);
    final repo = ref.read(libraryRepositoryProvider);
    final port = ref.read(fileOutPortProvider);
    final offerWifi = wifiShareOffered(ref);
    final shareableWifi = offerWifi ? _wifiShareableFor(selected) : const <MediaItem>[];
    final localFileItems = <MediaItem>[];
    final libraryFileItems = <MediaItem>[];
    var allFavourite = true;
    for (final raw in selected) {
      final entry = resolveFileEntryForMedia(store, repo, raw);
      final liveEntry = entry != null && !entry.isTrashed ? entry : null;
      if (liveEntry != null && store != null) {
        final item = mediaItemOfLibraryEntry(liveEntry, store.paths.entryFile(liveEntry.id, liveEntry.displayName));
        localFileItems.add(item);
        libraryFileItems.add(item);
        if (!liveEntry.isFavourite) allFavourite = false;
      } else {
        final resolved = _resolveItem(raw);
        if (!resolved.isRemote && LibraryRepository.mediaExists(resolved)) {
          localFileItems.add(localVideoItemOfMedia(resolved));
        }
      }
    }
    return [
      _PlaylistBarAction(
        id: 'play',
        label: 'Play',
        icon: DovoIcons.play,
        onPressed: () {
          _playAll(selected);
          _exitSelection();
        },
      ),
      _PlaylistBarAction(
        id: 'play-next',
        label: 'Play next',
        icon: DovoIcons.playNext,
        onPressed: () => unawaited(_enqueueSelectedNext(selected)),
      ),
      _PlaylistBarAction(
        id: 'queue',
        label: 'Add to queue',
        icon: DovoIcons.addToQueue,
        onPressed: () => unawaited(_enqueueSelectedLast(selected)),
      ),
      _PlaylistBarAction(
        id: 'playlist',
        label: 'Add to playlist…',
        icon: DovoIcons.videoPlaylistAdd,
        onPressed: () {
          unawaited(showDovoAddToVideoPlaylistSheet(context, selected));
          _exitSelection();
        },
      ),
      if (shareableWifi.isNotEmpty)
        _PlaylistBarAction(
          id: 'wifi-share',
          label: WifiShareLabels.share,
          icon: DovoIcons.network,
          onPressed: () {
            unawaited(shareOnWifi(context, ref, shareableWifi, title: _name));
            _exitSelection();
          },
        ),
      if (port != null && port.capabilities.canShare && localFileItems.isNotEmpty)
        _PlaylistBarAction(
          id: 'share',
          label: 'Share',
          icon: DovoIcons.share,
          onPressed: () {
            unawaited(runFileAction(context, ref, FileAction.share, localFileItems, anchor: anchorOf(context)));
            _exitSelection();
          },
        ),
      if (libraryFileItems.isNotEmpty)
        _PlaylistBarAction(
          id: 'favourite',
          label: allFavourite ? 'Unfavourite' : 'Favourite',
          icon: allFavourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
          onPressed: () {
            unawaited(runFileAction(context, ref, FileAction.favourite, libraryFileItems));
            _exitSelection();
          },
        ),
      _PlaylistBarAction(
        id: 'remove',
        label: 'Remove',
        icon: DovoIcons.removeCircle,
        onPressed: () => unawaited(_removeSelected(allItems)),
      ),
    ];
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
        if (_selecting) {
          return ListView.builder(
            padding: insets.copyWith(
              top: MediaQuery.paddingOf(context).top + dovoInnerTopInset,
              bottom: MediaQuery.paddingOf(context).bottom + 140,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final corners = DovoGroupScope.cornersAt(index, items.length, radius: DovoRadius.controlAll);
              return KeyedSubtree(
                key: ValueKey('selecting-${items[index].pathOrUri}'),
                child: ClipRRect(
                  borderRadius: corners,
                  child: ColoredBox(
                    color: DovoColors.surface,
                    child: DovoGroupScope(corners: corners, divided: index > 0, child: _row(items, index)),
                  ),
                ),
              );
            },
          );
        }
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
        final selectedIndex = _selecting ? _selectedKeys.indexOf(rawMedia.pathOrUri) : -1;
        final selectionOrder = selectedIndex >= 0 ? selectedIndex + 1 : null;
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
          highlighted: selectionOrder != null,
          onTap: _selecting ? () => _toggleSelected(rawMedia.pathOrUri) : () => _playFrom(items, index),
          trailing: _selecting
              ? SizedBox(
                  width: 40,
                  height: 40,
                  child: Center(child: SelectionCheckMark(order: selectionOrder)),
                )
              : Builder(builder: (rowContext) {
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

class _PlaylistBarAction {
  const _PlaylistBarAction({
    required this.id,
    required this.label,
    required this.icon,
    required this.onPressed,
  });

  final String id;
  final String label;
  final DovoIconData icon;
  final VoidCallback onPressed;
}

class _PlaylistSelectionBar extends StatelessWidget {
  const _PlaylistSelectionBar({
    required this.playlistName,
    required this.selectedCount,
    required this.onClear,
    required this.actions,
  });

  final String playlistName;
  final int selectedCount;
  final VoidCallback onClear;
  final List<_PlaylistBarAction> actions;

  @override
  Widget build(BuildContext context) {
    return DovoBottomChrome(
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        label: 'Video Playlist selection',
        child: DovoKeyboardSkirt(
          color: DovoColors.surface,
          child: DecoratedBox(
            key: const ValueKey('playlist-selection-bar'),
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
                  bottom: actions.isEmpty ? DovoSpacing.xs : DovoSpacing.md,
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
                            key: const ValueKey('playlist-selection-clear'),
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
                                selectedCount == 0 ? 'Tap videos to select' : selectionCountLabel(selectedCount),
                                key: const ValueKey('playlist-selection-count'),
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
                    if (actions.isNotEmpty)
                      SingleChildScrollView(
                        key: const ValueKey('playlist-selection-actions'),
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md),
                        child: Row(
                          children: [
                            for (final action in actions)
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
                                child: DovoButton.secondary(
                                  key: ValueKey('playlist-selection-action-${action.id}'),
                                  label: action.label,
                                  icon: action.icon,
                                  onPressed: action.onPressed,
                                ),
                              ),
                          ],
                        ),
                      ),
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
