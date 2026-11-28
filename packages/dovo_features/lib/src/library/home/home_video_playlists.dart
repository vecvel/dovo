// The video playlists. Home shows them as cards (DESIGN_SYSTEM §10.4: a 2×2 mosaic of the video playlist's
// first items, the name and the count, with the More menu) in one horizontal row, whose "See all"
// opens the Videos tab ([HomeVideoPlaylistsRow]). The Videos tab is the video playlists' place (owner
// 2026-11-27, no Video playlists screen): rows like Home's Recents with no header, a "New video playlist" row
// and "See more video playlists" loading more ([VideoPlaylistsList]). [HomeVideoPlaylistActions] holds the
// video playlist actions both share: New, Play, Shuffle, Rename and Delete.

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library_actions.dart';
import '../library_format.dart';
import '../library_providers.dart';
import '../library_widgets.dart';
import 'home_media_card.dart';
import 'home_resume_frame.dart';
import 'home_tabs.dart';

/// The video playlist actions of the Home and its Videos tab: New, Play, Shuffle, Rename and Delete,
/// with the 1.1 prompts, confirmations and toasts.
class HomeVideoPlaylistActions {
  /// Actions run from [context]; [onOpenPlayer] shows the player after Play, [onOpenVideoPlaylist]
  /// opens a video playlist (a new one is opened once created).
  const HomeVideoPlaylistActions(this.context, this.ref, {required this.onOpenPlayer, required this.onOpenVideoPlaylist});

  /// Where prompts, confirmations and toasts show.
  final BuildContext context;

  /// The library and the queue.
  final WidgetRef ref;

  /// Shows the player.
  final VoidCallback onOpenPlayer;

  /// Opens a video playlist by name.
  final ValueChanged<String> onOpenVideoPlaylist;

  /// The count line of a video playlist ("4 videos", "No videos yet").
  static String subtitle(VideoPlaylistSummary videoPlaylist) =>
      videoPlaylist.itemCount == 0 ? 'No videos yet' : formatCount(videoPlaylist.itemCount, 'video');

  /// The items of video playlist [name], in order.
  List<MediaRef> items(String name) => ref.read(libraryControllerProvider.notifier).videoPlaylistItems(name);

  /// Asks for a name, creates the video playlist and opens it.
  Future<void> create() async {
    final name = await promptNewVideoPlaylist(context, ref);
    if (name != null && context.mounted) onOpenVideoPlaylist(name);
  }

  /// Plays video playlist [name] (shuffled with [shuffle]); the menu disables Play on an empty one.
  void play(String name, {bool shuffle = false}) {
    final list = items(name);
    if (list.isEmpty) return;
    dovoPlayItems(ref, list, shuffle: shuffle);
    onOpenPlayer();
  }

  /// Asks for a new name.
  Future<void> rename(String name) async {
    // The new name shows in the list: no toast.
    await promptRenameVideoPlaylist(context, ref, name);
  }

  /// Asks first, then deletes the video playlist (never its videos).
  Future<void> delete(String name) async {
    if (!await confirmDeleteVideoPlaylist(context, name)) return;
    await ref.read(libraryControllerProvider.notifier).deleteVideoPlaylist(name);
  }

  /// The More menu of a video playlist row or card: Play, Shuffle, Rename and Delete.
  Widget menu(VideoPlaylistSummary videoPlaylist) => DovoMenuIconTrigger(
        icon: DovoIcons.more,
        tooltip: 'More',
        entries: [
          DovoMenuItem(
            label: 'Play',
            icon: DovoIcons.play,
            enabled: videoPlaylist.itemCount > 0,
            onTap: () => play(videoPlaylist.name),
          ),
          DovoMenuItem(
            label: 'Shuffle',
            icon: DovoIcons.shuffle,
            enabled: videoPlaylist.itemCount > 1,
            onTap: () => play(videoPlaylist.name, shuffle: true),
          ),
          const DovoMenuDivider(),
          DovoMenuItem(
            label: 'Rename',
            icon: DovoIcons.edit,
            onTap: () => rename(videoPlaylist.name),
          ),
          DovoMenuItem(
            label: 'Delete',
            icon: DovoIcons.delete,
            destructive: true,
            onTap: () => delete(videoPlaylist.name),
          ),
        ],
      );

  /// The card of [videoVideoPlaylist] with its menu.
  Widget card(VideoPlaylistSummary videoPlaylist) => HomeVideoPlaylistCard(
        name: videoPlaylist.name,
        subtitle: subtitle(videoPlaylist),
        items: items(videoPlaylist.name),
        onOpen: () => onOpenVideoPlaylist(videoPlaylist.name),
        trailing: menu(videoPlaylist),
      );
}

/// The Home's Video playlists section: video playlist cards in one horizontal row, with "See all" opening the
/// Videos tab, where the video playlists live. It draws nothing without video playlists.
class HomeVideoPlaylistsRow extends ConsumerWidget {
  /// The row; [onOpenPlayer] and [onOpenVideoPlaylist] are the router's.
  const HomeVideoPlaylistsRow({super.key, required this.onOpenPlayer, required this.onOpenVideoPlaylist, this.topSpacing});

  /// Shows the player after Play.
  final VoidCallback onOpenPlayer;

  /// Opens a video playlist by name.
  final ValueChanged<String> onOpenVideoPlaylist;

  /// Space above the header (the header's default when null).
  final double? topSpacing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final videoPlaylists = ref.watch(libraryControllerProvider.select((s) => s.videoPlaylists));
    // Re-read the mosaics when a video playlist's contents change.
    ref.watch(libraryControllerProvider.select((s) => s.videoPlaylistRevision));
    if (videoPlaylists.isEmpty) return const SizedBox.shrink(key: ValueKey('home-video-playlists-row-hidden'));
    final actions = HomeVideoPlaylistActions(context, ref, onOpenPlayer: onOpenPlayer, onOpenVideoPlaylist: onOpenVideoPlaylist);
    return Column(
      key: const ValueKey('home-video-playlists-row'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          'Video Playlists',
          prominent: true,
          topSpacing: topSpacing ?? DovoSpacing.section,
          action: DovoButton.text(
            key: const ValueKey('home-video-playlists-see-all'),
            label: 'See all',
            size: DovoButtonSize.sm,
            onPressed: () => const HomeTabRequestNotification(HomeTab.videos).dispatch(context),
          ),
        ),
        HomeMediaCardRow(children: [for (final videoPlaylist in videoPlaylists) actions.card(videoPlaylist)]),
      ],
    );
  }
}

/// The Videos tab's video playlists (owner 2026-11-27): rows in one grouped list like the Home's Recents
/// (the video playlist icon, the name, the count and the More menu), with no section header, so the
/// videos below don't read as part of it. [pageSize] video playlists show, then a "New video playlist" row,
/// then "See more video playlists" (when there are more) loading [pageSize] more above it, or, once all
/// show past the first page, "See less" folding them back. Without video playlists only "New video playlist"
/// shows.
class VideoPlaylistsList extends ConsumerStatefulWidget {
  /// The list; [onOpenPlayer] and [onOpenVideoPlaylist] are the router's.
  const VideoPlaylistsList({super.key, required this.onOpenPlayer, required this.onOpenVideoPlaylist, this.pageSize = 5});

  /// The "New video playlist" row's label.
  static const String newVideoPlaylist = 'New Video Playlist';

  /// The "New video playlist" row's line under its label.
  static const String newVideoPlaylistSubtitle = 'Collect videos and links to play in order';

  /// The "See more" row's label.
  static const String seeMore = 'See more Video Playlists';

  /// The "See less" row's label.
  static const String seeLess = 'See less';

  /// Shows the player after Play.
  final VoidCallback onOpenPlayer;

  /// Opens a video playlist by name.
  final ValueChanged<String> onOpenVideoPlaylist;

  /// Video playlists shown at first and added by each "See more".
  final int pageSize;

  @override
  ConsumerState<VideoPlaylistsList> createState() => _VideoPlaylistsListState();
}

class _VideoPlaylistsListState extends ConsumerState<VideoPlaylistsList> {
  late int _shown = widget.pageSize;

  @override
  Widget build(BuildContext context) {
    final videoPlaylists = ref.watch(libraryControllerProvider.select((s) => s.videoPlaylists));
    final actions = HomeVideoPlaylistActions(context, ref, onOpenPlayer: widget.onOpenPlayer, onOpenVideoPlaylist: widget.onOpenVideoPlaylist);
    return DovoGroupedList(
      key: const ValueKey('videos-video-playlists'),
      children: [
        for (final videoPlaylist in videoPlaylists.take(_shown))
          DovoListTile(
            key: ValueKey('videos-video-playlist-${videoPlaylist.name}'),
            leading: const DovoIconTile(DovoIcons.videoPlaylist),
            title: videoPlaylist.name,
            subtitle: HomeVideoPlaylistActions.subtitle(videoPlaylist),
            borderRadius: BorderRadius.zero,
            semanticLabel: 'Video Playlist ${videoPlaylist.name}, ${HomeVideoPlaylistActions.subtitle(videoPlaylist)}',
            onTap: () => widget.onOpenVideoPlaylist(videoPlaylist.name),
            trailing: actions.menu(videoPlaylist),
          ),
        DovoListTile(
          key: const ValueKey('videos-video-playlists-new'),
          leading: const DovoIconTile(DovoIcons.add),
          title: VideoPlaylistsList.newVideoPlaylist,
          subtitle: VideoPlaylistsList.newVideoPlaylistSubtitle,
          borderRadius: BorderRadius.zero,
          onTap: actions.create,
        ),
        if (videoPlaylists.length > _shown)
          DovoListTile(
            key: const ValueKey('videos-video-playlists-more'),
            title: VideoPlaylistsList.seeMore,
            borderRadius: BorderRadius.zero,
            trailing: const DovoIcon(DovoIcons.chevronDown, size: DovoIconSizes.lg, color: DovoColors.chevron),
            onTap: () => setState(() => _shown += widget.pageSize),
          )
        else if (videoPlaylists.length > widget.pageSize)
          DovoListTile(
            key: const ValueKey('videos-video-playlists-less'),
            title: VideoPlaylistsList.seeLess,
            borderRadius: BorderRadius.zero,
            trailing: const DovoIcon(DovoIcons.chevronUp, size: DovoIconSizes.lg, color: DovoColors.chevron),
            onTap: () => setState(() => _shown = widget.pageSize),
          ),
      ],
    );
  }
}

/// One video playlist card.
class HomeVideoPlaylistCard extends StatelessWidget {
  /// The card of video playlist [name] holding [items] ([count] in all); [onOpen] opens it, [trailing]
  /// is its More menu.
  const HomeVideoPlaylistCard({
    super.key,
    required this.name,
    required this.subtitle,
    required this.items,
    this.onOpen,
    this.trailing,
  });

  /// The video playlist name.
  final String name;

  /// The count line ("4 videos", "No videos yet").
  final String subtitle;

  /// The first items (up to four are drawn in the mosaic).
  final List<MediaRef> items;

  /// Opens the video playlist.
  final VoidCallback? onOpen;

  /// The More menu.
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: ValueKey('home-video-playlist-$name'),
      child: HomeMediaCard(
        title: name,
        subtitle: subtitle,
        icon: DovoIcons.videoPlaylist,
        showPlay: false,
        thumbnail: items.isEmpty ? null : _Mosaic(items: items.take(4).toList()),
        onTap: onOpen,
        trailing: trailing,
      ),
    );
  }
}

/// A 2×2 mosaic of available video thumbnails; cells past [items.length] or without an available
/// local file fall back to the video playlist icon placeholder.
class _Mosaic extends StatelessWidget {
  const _Mosaic({required this.items});

  final List<MediaRef> items;

  static const _fallback = HomeMediaPlaceholder(
    icon: DovoIcons.videoPlaylist,
    iconSize: DovoIconSizes.md,
  );

  @override
  Widget build(BuildContext context) {
    Widget cell(int i) {
      if (i >= items.length) return _fallback;
      return homeLocalMediaThumbnail(
            items[i],
            idPrefix: 'playlist',
            fallbackIcon: DovoIcons.videoPlaylist,
            fallbackIconSize: DovoIconSizes.md,
          ) ??
          _fallback;
    }

    Widget row(int first) => Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: cell(first)),
              const SizedBox(width: DovoSpacing.xxs),
              Expanded(child: cell(first + 1)),
            ],
          ),
        );
    return ColoredBox(
      color: DovoColors.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [row(0), const SizedBox(height: DovoSpacing.xxs), row(2)],
      ),
    );
  }
}
