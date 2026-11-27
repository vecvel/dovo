// OWNER: HOM-18
// EXTENDED: owner 2026-11-27 (the playlists live on the Videos tab, above the videos, which keep
// no title; there is no Playlists screen)
//
// The `Videos` tab (ARCH v1.2 V2-114; HOM plan §5.2): the Playlists list (the "Playlists" header
// with New, rows like the Home's Recents, "See more playlists" loading more; nothing without
// playlists), then the Dovo library's videos as a grid of
// 16:9 media cards (2 / 4 / 6 columns) with HOM-13's badge overlay (duration pill, resolution,
// frame rate >= 50, HDR; V2-110), in the order and with the filters of the Home's Sort and filter
// sheet (Newest, Oldest, Name, Size; Favourites, Unwatched, length), like the Photos and
// Documents tabs. Continue watching is on the Home tab, projects on the Editor tab.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart';
import '../filters/home_tab_options.dart';
import '../filters/library_filters.dart';
import '../home/home_grid.dart';
import '../home/home_media_card.dart';
import '../home/home_playlists.dart' show VideosPlaylistsList;
import '../library_providers.dart' show libraryControllerProvider;
import '../home/home_tab_host.dart' show homeTabTopInset;
import '../home/leading_space_trim.dart';
import '../home/home_tabs.dart';
import '../library_widgets.dart';
import 'all_tab.dart' show LibraryFilterEmpty;

/// The `Videos` tab.
class VideosTab extends ConsumerWidget {
  /// The tab; [onOpenEntry] plays a Dovo video; with [onOpenPlaylist] (and [onOpenPlayer] for a
  /// playlist's Play) the Playlists list heads it.
  const VideosTab({super.key, this.onOpenEntry, this.actions, this.onOpenPlayer, this.onOpenPlaylist});

  /// Plays a Dovo video.
  final LibraryEntryOpen? onOpenEntry;

  /// The cards' menu (Delete, Move, More…) and the selection item; null for none.
  final LibraryEntryActions? actions;

  /// Shows the player after a playlist's Play.
  final VoidCallback? onOpenPlayer;

  /// Opens a playlist by name; null leaves the Playlists row out.
  final ValueChanged<String>? onOpenPlaylist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The Home's Sort and filter sheet sets the order and filters of All videos.
    final options = ref.watch(homeTabOptionsProvider(HomeTab.videos));
    final videos = ref.watch(libraryVideosProvider(options));
    final filtered = options.filterLabels.isNotEmpty;
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        final padding =
            insets.copyWith(top: homeTabTopInset, bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl);
        final side = padding.copyWith(top: 0, bottom: 0);
        final gridWidth = constraints.maxWidth - side.horizontal;
        final columns = homeAdaptiveColumns(gridWidth);
        final openPlaylist = onOpenPlaylist;
        final hasPlaylists = openPlaylist != null && ref.watch(libraryControllerProvider.select((s) => s.playlists.isNotEmpty));
        // The Playlists list, then the videos without a title of their own (owner 2026-11-27).
        final header = <Widget>[
          if (hasPlaylists) ...[
            VideosPlaylistsList(onOpenPlayer: onOpenPlayer ?? () {}, onOpenPlaylist: openPlaylist),
            // The gap between two Home sections.
            const SizedBox(height: DovoSpacing.section),
          ],
          if (videos.isEmpty)
            filtered
                ? const DovoInlineEmpty(
                    key: ValueKey('videos-filtered-empty'),
                    icon: DovoIcons.filterOff,
                    title: 'No videos match',
                    message: 'Change or clear the filters to see more videos.',
                  )
                : const LibraryFilterEmpty(filter: LibraryFilter.videos),
        ];
        // Hold a card to start selecting; drag on to pick a range (owner 2026-11-23).
        return LibraryEntrySelectionRegion(
          entries: videos,
          mediaOf: actions?.mediaOf,
          child: CustomScrollView(
            key: const PageStorageKey('library-videos-tab'),
            slivers: [
            // The frame's header overlays the page's top.
              const DovoFrameTopInsetSliver(),
              SliverPadding(
                padding: padding.copyWith(bottom: 0),
                sliver: SliverList.list(children: [
                  // The first section's title starts right at the page's top inset, as on every tab
                  // (its header row centres the title inside the action's taller tap target).
                  if (header.isNotEmpty) LeadingSpaceTrim.toFirstText(child: header.first),
                  ...header.skip(1),
                ]),
              ),
              if (videos.length > 0)
                SliverPadding(
                  // No header above the grid: its first row starts at the page's top inset, as on
                  // the Photos and Documents tabs.
                  padding: side,
                  sliver: homeSliverCardGrid(
                    key: ValueKey('videos-grid-${options.sort.name}'),
                    columns: columns,
                    width: gridWidth,
                    // A 16:9 media card with the name, the size · date line and its menu (or the
                    // pick mark while selecting, the same size; owner 2026-11-23).
                    extent: (cell, context) => homeMediaCardExtent(cell, context),
                    itemCount: videos.length,
                    itemBuilder: (context, i) {
                      final entry = videos.at(i);
                      if (entry == null) return const SizedBox.shrink();
                      return libraryEntrySlot(
                          i,
                          LibraryVideoTile(
                              entry: entry, onOpen: onOpenEntry, actions: actions ?? LibraryEntryActions.none));
                    },
                  ),
                ),
              SliverToBoxAdapter(child: SizedBox(height: padding.bottom)),
            ],
          ),
        );
      },
    );
  }
}
