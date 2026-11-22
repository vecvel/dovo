// OWNER: HOM-18
// EXTENDED: owner 2026-11-22 (the Videos tab shows just the videos)
//
// The `Videos` tab (ARCH v1.2 V2-114; HOM plan §5.2): the Danaview library's videos as a grid of
// 16:9 media cards (2 / 4 / 6 columns) with HOM-13's badge overlay (duration pill, resolution,
// frame rate >= 50, HDR; V2-110), in the order and with the filters of the Home's Sort and filter
// sheet (Newest, Oldest, Name, Size; Favourites, Unwatched, length), like the Photos and
// Documents tabs. Continue watching and Playlists are on the Home tab, projects on the Editor tab.

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart';
import '../filters/home_tab_options.dart';
import '../filters/library_filters.dart';
import '../home/home_grid.dart';
import '../home/home_media_card.dart';
import '../home/home_tab_host.dart' show homeTabTopInset;
import '../home/leading_space_trim.dart';
import '../home/home_tabs.dart';
import '../library_widgets.dart';
import 'all_tab.dart' show LibraryFilterEmpty;

/// Continue watching cards shown in the row before "Show all".
const int videosTabRecentPreview = 6;

/// The `Videos` tab.
class VideosTab extends ConsumerStatefulWidget {
  /// The tab. [onOpenPlayer] shows the player; [onOpenPlaylist] opens the 1.1 playlist screen
  /// (null hides the Playlists row); [onOpenEntry] plays a Danaview video. [onOpenFolder] is kept
  /// for callers of the earlier tab (folders now live on the Home tab and the Folders screen).
  const VideosTab({super.key, required this.onOpenPlayer, this.onOpenPlaylist, this.onOpenFolder, this.onOpenEntry});

  /// Shows the player.
  final VoidCallback onOpenPlayer;

  /// Opens a playlist by name.
  final ValueChanged<String>? onOpenPlaylist;

  /// Opens a linked folder's path in the 1.1 browser (unused by this tab).
  final ValueChanged<String>? onOpenFolder;

  /// Plays a Danaview video.
  final LibraryEntryOpen? onOpenEntry;

  @override
  ConsumerState<VideosTab> createState() => _VideosTabState();
}

class _VideosTabState extends ConsumerState<VideosTab> {



  @override
  Widget build(BuildContext context) {
    // The Home's Sort and filter sheet sets the order and filters of All videos.
    final options = ref.watch(homeTabOptionsProvider(HomeTab.videos));
    final videos = ref.watch(libraryVideosProvider(options));
    final filtered = options.filterLabels.isNotEmpty;
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = danaviewLibraryInsets(constraints.maxWidth);
        final padding = insets.copyWith(top: homeTabTopInset, bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl);
        final side = padding.copyWith(top: 0, bottom: 0);
        final gridWidth = constraints.maxWidth - side.horizontal;
        final columns = homeAdaptiveColumns(gridWidth);
        // Just the videos, like the Photos and Documents tabs (owner 2026-11-22): Continue
        // watching and Playlists are on Home, projects on the Editor tab.
        final header = <Widget>[
          if (videos.isEmpty)
            filtered
                ? const DanaviewInlineEmpty(
                    key: ValueKey('videos-filtered-empty'),
                    icon: Icons.filter_alt_off_rounded,
                    title: 'No videos match',
                    message: 'Change or clear the filters to see more videos.',
                  )
                : const LibraryFilterEmpty(filter: LibraryFilter.videos),
        ];
        return CustomScrollView(
          key: const PageStorageKey('library-videos-tab'),
          slivers: [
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
                  // A 16:9 media card with the name and the size · date line; no menu.
                  extent: (cell, context) => homeMediaCardExtent(cell, context, menu: false),
                  itemCount: videos.length,
                  itemBuilder: (context, i) {
                    final entry = videos.at(i);
                    if (entry == null) return const SizedBox.shrink();
                    return LibraryVideoTile(entry: entry, onOpen: widget.onOpenEntry);
                  },
                ),
              ),
            SliverToBoxAdapter(child: SizedBox(height: padding.bottom)),
          ],
        );
      },
    );
  }
}
