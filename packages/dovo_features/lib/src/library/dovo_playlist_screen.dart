import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'library_actions.dart';
import 'library_format.dart';
import 'library_providers.dart';
import 'library_widgets.dart';
import 'media_picker.dart';
import 'open_link_dialog.dart';

/// A playlist: play/shuffle, add videos or links, reorder by dragging, rename and delete.
class DovoPlaylistScreen extends ConsumerStatefulWidget {
  const DovoPlaylistScreen({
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
  ConsumerState<DovoPlaylistScreen> createState() => _DovoPlaylistScreenState();
}

class _DovoPlaylistScreenState extends ConsumerState<DovoPlaylistScreen> {
  late String _name = widget.name;
  List<MediaRef>? _lastItems;
  List<MediaRef>? _optimisticOrder;
  int _pendingMoves = 0;
  bool _closing = false;
  bool _busy = false;

  @override
  void didUpdateWidget(DovoPlaylistScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name) _name = widget.name;
  }

  void _playFrom(List<MediaRef> items, int index, {bool shuffle = false}) {
    if (!LibraryRepository.mediaExists(items[index])) {
      DovoToast.show(
        context,
        "This file isn't available anymore. It may have been moved or deleted.",
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
      return;
    }
    final playable = [
      for (var i = 0; i < items.length; i++)
        if (i == index || LibraryRepository.mediaExists(items[i])) items[i],
    ];
    dovoPlayItems(ref, playable, startIndex: playable.indexOf(items[index]), shuffle: shuffle);
    widget.onOpenPlayer();
  }

  void _playAll(List<MediaRef> items, {bool shuffle = false}) {
    final playable = items.where(LibraryRepository.mediaExists).toList();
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
      final refs = await pickVideoRefs();
      if (refs.isNotEmpty && mounted) await addToPlaylistWithFeedback(context, ref, _name, refs);
    } catch (e) {
      if (mounted) showDovoError(context, e);
    } finally {
      _busy = false;
    }
  }

  Future<void> _addLink() async {
    final media = await showDovoOpenLinkDialog(
      context,
      title: 'Add link',
      confirmLabel: 'Add',
      confirmIcon: DovoIcons.add,
    );
    if (media != null && mounted) await addToPlaylistWithFeedback(context, ref, _name, [media]);
  }

  Future<void> _rename() async {
    final renamed = await promptRenamePlaylist(context, ref, _name);
    if (renamed == null || !mounted) return;
    setState(() => _name = renamed);
    widget.onRenamed(renamed);
  }

  Future<void> _delete() async {
    final name = _name;
    if (!await confirmDeletePlaylist(context, name) || !mounted) return;
    setState(() => _closing = true);
    await ref.read(libraryControllerProvider.notifier).deletePlaylist(name);
    if (!mounted) return;
    showDovoSuccess(context, 'Deleted "$name"');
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
      await ref.read(libraryControllerProvider.notifier).movePlaylistItem(_name, from, to);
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
    final watched = ref.watch(playlistItemsProvider(_name));
    if (watched != null) _lastItems = watched;
    final items = _optimisticOrder ?? watched ?? (_closing ? _lastItems : null);

    return DovoRefreshOnReturn(
      onReturn: () => ref.read(libraryControllerProvider.notifier).refresh(),
      child: Scaffold(
        backgroundColor: DovoColors.background,
        body: DovoLibraryFrame(
          topBar: DovoLibraryTopBar(
            title: _name,
            subtitle: items == null ? 'Playlist' : 'Playlist · ${formatCount(items.length, 'video')}',
            onBack: widget.onBack,
            actions: [
              if (items != null)
                DovoMenuIconTrigger(
                  icon: DovoIcons.more,
                  tooltip: 'Playlist options',
                  entries: [
                    DovoMenuItem(label: 'Rename', icon: DovoIcons.edit, onTap: _rename),
                    DovoMenuItem(
                      label: 'Delete playlist',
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
        icon: DovoIcons.playlistRemove,
        title: 'Playlist not found',
        message: 'It may have been renamed or deleted.',
        actions: [DovoButton.secondary(label: 'Go back', icon: DovoIcons.back, onPressed: widget.onBack)],
      );
    }
    if (items.isEmpty) {
      return DovoEmptyState(
        icon: DovoIcons.playlist,
        title: 'This playlist is empty',
        message: 'Add videos from your device or paste a link to a stream.',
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
          header: _PlaylistHeader(
            count: items.length,
            onPlay: () => _playAll(items),
            onShuffle: () => _playAll(items, shuffle: true),
            onAddVideos: _addVideos,
            onAddLink: _addLink,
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
                    child: _row(items, index, divider: false),
                  ),
                ),
              );
            },
          ),
          itemBuilder: (context, index) => KeyedSubtree(
            key: ValueKey(items[index].pathOrUri),
            child: _row(items, index, divider: index < items.length - 1),
          ),
        );
      },
    );
  }

  Widget _row(List<MediaRef> items, int index, {required bool divider}) {
    final media = items[index];
    final exists = LibraryRepository.mediaExists(media);
    final resume = ref.read(libraryControllerProvider.notifier).resumeInfoFor(media);
    final row = DovoLibraryRow(
      leading: DovoIconTile(mediaIcon(media)),
      title: media.title,
      titleMaxLines: 2,
      badge: episodeLabel(media),
      subtitle: mediaSubtitle(media, resume, exists: exists, fallback: parentFolderName(media.pathOrUri)),
      progress: exists ? resume?.progress : null,
      dimmed: !exists,
      onTap: () => _playFrom(items, index),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DovoMenuIconTrigger(
            icon: DovoIcons.more,
            tooltip: 'More',
            entries: [
              DovoMenuItem(
                label: 'Play from here',
                icon: DovoIcons.play,
                enabled: exists,
                onTap: () => _playFrom(items, index),
              ),
              const DovoMenuDivider(),
              DovoMenuItem(
                label: 'Remove from playlist',
                icon: DovoIcons.removeCircle,
                destructive: true,
                onTap: () => ref.read(libraryControllerProvider.notifier).removeFromPlaylist(_name, index),
              ),
            ],
          ),
          ReorderableDragStartListener(
            index: index,
            child: const Tooltip(
              message: 'Drag to reorder',
              child: SizedBox(
                width: 36,
                height: 44,
                child: DovoIcon(DovoIcons.dragHandle, size: 20, color: DovoColors.textMuted),
              ),
            ),
          ),
        ],
      ),
    );
    if (!divider) return row;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [row, const DovoRowDivider()],
    );
  }
}

class _PlaylistHeader extends StatelessWidget {
  const _PlaylistHeader({
    required this.count,
    required this.onPlay,
    required this.onShuffle,
    required this.onAddVideos,
    required this.onAddLink,
  });

  final int count;
  final VoidCallback onPlay;
  final VoidCallback onShuffle;
  final VoidCallback onAddVideos;
  final VoidCallback onAddLink;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const DovoIconTile(DovoIcons.playlist, size: 56),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatCount(count, 'video'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.title,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      count > 1 ? 'Drag the handle to change the order' : 'Add more videos or links anytime',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.caption,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: DovoSpacing.lg),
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
                  const SizedBox(height: DovoSpacing.sm),
                  DovoButtonBar(
                    reverseWhenStacked: false,
                    children: [
                      DovoButton.ghost(
                        label: 'Add videos',
                        icon: DovoIcons.videos,
                        size: DovoButtonSize.sm,
                        onPressed: onAddVideos,
                      ),
                      DovoButton.ghost(
                        label: 'Add link',
                        icon: DovoIcons.link,
                        size: DovoButtonSize.sm,
                        onPressed: onAddLink,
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
