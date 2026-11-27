// The playlists. Home shows them as cards (DESIGN_SYSTEM §10.4: a 2×2 mosaic of the playlist's
// first items, the name and the count, with the More menu) in one horizontal row, whose "See all"
// opens the Videos tab ([HomePlaylistsRow]). The Videos tab is the playlists' place (owner
// 2026-11-27, no Playlists screen): rows like Home's Recents with no header, a "New playlist" row
// and "See more playlists" loading more ([VideosPlaylistsList]). [HomePlaylistActions] holds the
// playlist actions both share: New, Play, Shuffle, Rename and Delete.

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library_actions.dart';
import '../library_format.dart';
import '../library_providers.dart';
import '../library_widgets.dart';
import 'home_media_card.dart';
import 'home_tabs.dart';

/// The playlist actions of the Home and its Videos tab: New, Play, Shuffle, Rename and Delete,
/// with the 1.1 prompts, confirmations and toasts.
class HomePlaylistActions {
  /// Actions run from [context]; [onOpenPlayer] shows the player after Play, [onOpenPlaylist]
  /// opens a playlist (a new one is opened once created).
  const HomePlaylistActions(this.context, this.ref, {required this.onOpenPlayer, required this.onOpenPlaylist});

  /// Where prompts, confirmations and toasts show.
  final BuildContext context;

  /// The library and the queue.
  final WidgetRef ref;

  /// Shows the player.
  final VoidCallback onOpenPlayer;

  /// Opens a playlist by name.
  final ValueChanged<String> onOpenPlaylist;

  /// The count line of a playlist ("4 videos", "No videos yet").
  static String subtitle(PlaylistSummary playlist) =>
      playlist.itemCount == 0 ? 'No videos yet' : formatCount(playlist.itemCount, 'video');

  /// The items of playlist [name], in order.
  List<MediaRef> items(String name) => ref.read(libraryControllerProvider.notifier).playlistItems(name);

  /// Asks for a name, creates the playlist and opens it.
  Future<void> create() async {
    final name = await promptNewPlaylist(context, ref);
    if (name != null && context.mounted) onOpenPlaylist(name);
  }

  /// Plays playlist [name] (shuffled with [shuffle]); the menu disables Play on an empty one.
  void play(String name, {bool shuffle = false}) {
    final list = items(name);
    if (list.isEmpty) return;
    dovoPlayItems(ref, list, shuffle: shuffle);
    onOpenPlayer();
  }

  /// Asks for a new name.
  Future<void> rename(String name) async {
    // The new name shows in the list: no toast.
    await promptRenamePlaylist(context, ref, name);
  }

  /// Asks first, then deletes the playlist (never its videos).
  Future<void> delete(String name) async {
    if (!await confirmDeletePlaylist(context, name)) return;
    await ref.read(libraryControllerProvider.notifier).deletePlaylist(name);
  }

  /// The More menu of a playlist row or card: Play, Shuffle, Rename and Delete.
  Widget menu(PlaylistSummary playlist) => DovoMenuIconTrigger(
        icon: DovoIcons.more,
        tooltip: 'More',
        entries: [
          DovoMenuItem(
            label: 'Play',
            icon: DovoIcons.play,
            enabled: playlist.itemCount > 0,
            onTap: () => play(playlist.name),
          ),
          DovoMenuItem(
            label: 'Shuffle',
            icon: DovoIcons.shuffle,
            enabled: playlist.itemCount > 1,
            onTap: () => play(playlist.name, shuffle: true),
          ),
          const DovoMenuDivider(),
          DovoMenuItem(
            label: 'Rename',
            icon: DovoIcons.edit,
            onTap: () => rename(playlist.name),
          ),
          DovoMenuItem(
            label: 'Delete',
            icon: DovoIcons.delete,
            destructive: true,
            onTap: () => delete(playlist.name),
          ),
        ],
      );

  /// The card of [playlist] with its menu.
  Widget card(PlaylistSummary playlist) => HomePlaylistCard(
        name: playlist.name,
        subtitle: subtitle(playlist),
        items: items(playlist.name),
        onOpen: () => onOpenPlaylist(playlist.name),
        trailing: menu(playlist),
      );
}

/// The Home's Playlists section: playlist cards in one horizontal row, with "See all" opening the
/// Videos tab, where the playlists live. It draws nothing without playlists.
class HomePlaylistsRow extends ConsumerWidget {
  /// The row; [onOpenPlayer] and [onOpenPlaylist] are the router's.
  const HomePlaylistsRow({super.key, required this.onOpenPlayer, required this.onOpenPlaylist, this.topSpacing});

  /// Shows the player after Play.
  final VoidCallback onOpenPlayer;

  /// Opens a playlist by name.
  final ValueChanged<String> onOpenPlaylist;

  /// Space above the header (the header's default when null).
  final double? topSpacing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = ref.watch(libraryControllerProvider.select((s) => s.playlists));
    // Re-read the mosaics when a playlist's contents change.
    ref.watch(libraryControllerProvider.select((s) => s.playlistRevision));
    if (playlists.isEmpty) return const SizedBox.shrink(key: ValueKey('home-playlists-row-hidden'));
    final actions = HomePlaylistActions(context, ref, onOpenPlayer: onOpenPlayer, onOpenPlaylist: onOpenPlaylist);
    return Column(
      key: const ValueKey('home-playlists-row'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          'Playlists',
          prominent: true,
          topSpacing: topSpacing ?? DovoSpacing.section,
          action: DovoButton.text(
            key: const ValueKey('home-playlists-see-all'),
            label: 'See all',
            size: DovoButtonSize.sm,
            onPressed: () => const HomeTabRequestNotification(HomeTab.videos).dispatch(context),
          ),
        ),
        HomeMediaCardRow(children: [for (final playlist in playlists) actions.card(playlist)]),
      ],
    );
  }
}

/// The Videos tab's playlists (owner 2026-11-27): rows in one grouped list like the Home's Recents
/// (the playlist icon, the name, the count and the More menu), with no section header, so the
/// videos below don't read as part of it. [pageSize] playlists show, then a "New playlist" row,
/// then "See more playlists" (when there are more) loading [pageSize] more above it, or, once all
/// show past the first page, "See less" folding them back. Without playlists only "New playlist"
/// shows.
class VideosPlaylistsList extends ConsumerStatefulWidget {
  /// The list; [onOpenPlayer] and [onOpenPlaylist] are the router's.
  const VideosPlaylistsList({super.key, required this.onOpenPlayer, required this.onOpenPlaylist, this.pageSize = 5});

  /// The "New playlist" row's label.
  static const String newPlaylist = 'New playlist';

  /// The "New playlist" row's line under its label.
  static const String newPlaylistSubtitle = 'Collect videos and links to play in order';

  /// The "See more" row's label.
  static const String seeMore = 'See more playlists';

  /// The "See less" row's label.
  static const String seeLess = 'See less';

  /// Shows the player after Play.
  final VoidCallback onOpenPlayer;

  /// Opens a playlist by name.
  final ValueChanged<String> onOpenPlaylist;

  /// Playlists shown at first and added by each "See more".
  final int pageSize;

  @override
  ConsumerState<VideosPlaylistsList> createState() => _VideosPlaylistsListState();
}

class _VideosPlaylistsListState extends ConsumerState<VideosPlaylistsList> {
  late int _shown = widget.pageSize;

  @override
  Widget build(BuildContext context) {
    final playlists = ref.watch(libraryControllerProvider.select((s) => s.playlists));
    final actions = HomePlaylistActions(context, ref, onOpenPlayer: widget.onOpenPlayer, onOpenPlaylist: widget.onOpenPlaylist);
    return DovoGroupedList(
      key: const ValueKey('videos-playlists'),
      children: [
        for (final playlist in playlists.take(_shown))
          DovoListTile(
            key: ValueKey('videos-playlist-${playlist.name}'),
            leading: const DovoIconTile(DovoIcons.playlist),
            title: playlist.name,
            subtitle: HomePlaylistActions.subtitle(playlist),
            borderRadius: BorderRadius.zero,
            semanticLabel: 'Playlist ${playlist.name}, ${HomePlaylistActions.subtitle(playlist)}',
            onTap: () => widget.onOpenPlaylist(playlist.name),
            trailing: actions.menu(playlist),
          ),
        DovoListTile(
          key: const ValueKey('videos-playlists-new'),
          leading: const DovoIconTile(DovoIcons.add),
          title: VideosPlaylistsList.newPlaylist,
          subtitle: VideosPlaylistsList.newPlaylistSubtitle,
          borderRadius: BorderRadius.zero,
          onTap: actions.create,
        ),
        if (playlists.length > _shown)
          DovoListTile(
            key: const ValueKey('videos-playlists-more'),
            title: VideosPlaylistsList.seeMore,
            borderRadius: BorderRadius.zero,
            trailing: const DovoIcon(DovoIcons.chevronDown, size: 20, color: DovoColors.chevron),
            onTap: () => setState(() => _shown += widget.pageSize),
          )
        else if (playlists.length > widget.pageSize)
          DovoListTile(
            key: const ValueKey('videos-playlists-less'),
            title: VideosPlaylistsList.seeLess,
            borderRadius: BorderRadius.zero,
            trailing: const DovoIcon(DovoIcons.chevronUp, size: 20, color: DovoColors.chevron),
            onTap: () => setState(() => _shown = widget.pageSize),
          ),
      ],
    );
  }
}

/// One playlist card.
class HomePlaylistCard extends StatelessWidget {
  /// The card of playlist [name] holding [items] ([count] in all); [onOpen] opens it, [trailing]
  /// is its More menu.
  const HomePlaylistCard({
    super.key,
    required this.name,
    required this.subtitle,
    required this.items,
    this.onOpen,
    this.trailing,
  });

  /// The playlist name.
  final String name;

  /// The count line ("4 videos", "No videos yet").
  final String subtitle;

  /// The first items (up to four are drawn in the mosaic).
  final List<MediaRef> items;

  /// Opens the playlist.
  final VoidCallback? onOpen;

  /// The More menu.
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: ValueKey('home-playlist-$name'),
      child: HomeMediaCard(
        title: name,
        subtitle: subtitle,
        icon: DovoIcons.playlist,
        showPlay: false,
        thumbnail: items.isEmpty ? null : _Mosaic(items: items.take(4).toList()),
        onTap: onOpen,
        trailing: trailing,
      ),
    );
  }
}

/// A 2×2 mosaic of neutral item tiles with 2 pt gaps; missing cells stay placeholder grey.
class _Mosaic extends StatelessWidget {
  const _Mosaic({required this.items});

  final List<MediaRef> items;

  @override
  Widget build(BuildContext context) {
    Widget cell(int i) => i < items.length
        ? HomeMediaPlaceholder(icon: mediaIcon(items[i]))
        : const ColoredBox(color: DovoColors.mediaPlaceholder);
    Widget row(int first) => Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [Expanded(child: cell(first)), const SizedBox(width: 2), Expanded(child: cell(first + 1))],
          ),
        );
    return ColoredBox(
      color: DovoColors.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [row(0), const SizedBox(height: 2), row(2)],
      ),
    );
  }
}
