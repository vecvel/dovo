// The Overview's Videos section (owner 2026-12-03): the newest Dovo videos as one row of the Videos
// tab's cards, with See all opening the Videos tab, so a video shows on Home as soon as it is
// imported (photos have the Photos tray, documents the Documents section). It draws nothing when
// there are no videos, so Home never shows an empty section.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../filters/entry_widgets.dart';
import '../filters/filter_providers.dart';
import '../filters/library_filters.dart';
import '../library_widgets.dart';
import 'home_media_card.dart';
import 'home_tabs.dart';

/// The Videos section of the Overview.
class HomeVideosSection extends ConsumerWidget {
  /// The section; [onOpenEntry] plays a video, [limit] cards at most; [actions] give the cards
  /// the same ⋯ menu as the Videos tab.
  const HomeVideosSection({super.key, required this.onOpenEntry, this.actions, this.limit = 8});

  /// Plays a video.
  final LibraryEntryOpen onOpenEntry;

  /// The cards' menu actions (the app's own, as on the tabs).
  final LibraryEntryActions? actions;

  /// How many videos the row shows.
  final int limit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entries = ref.watch(libraryFilterEntriesProvider((filter: LibraryFilter.videos, subFilter: null)));
    if (entries.isEmpty) return const SizedBox.shrink(key: ValueKey('home-videos-hidden'));
    final shown = [
      for (var i = 0; i < entries.length && i < limit; i++)
        if (entries.at(i) case final entry?) entry,
    ];
    return Column(
      key: const ValueKey('home-videos'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          'Videos',
          prominent: true,
          action: DovoButton.text(
            key: const ValueKey('home-videos-see-all'),
            label: 'See all',
            size: DovoButtonSize.sm,
            onPressed: () => const HomeTabRequestNotification(HomeTab.videos).dispatch(context),
          ),
        ),
        LayoutBuilder(
          builder: (context, constraints) {
            final width = homeMediaCardWidth(constraints.maxWidth);
            final height = homeMediaCardExtent(width, context);
            return SizedBox(
              height: height,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                itemCount: shown.length,
                separatorBuilder: (context, index) => const SizedBox(width: homeMediaCardGap),
                itemBuilder: (context, index) => SizedBox(
                  width: width,
                  child: LibraryVideoTile(
                    entry: shown[index],
                    onOpen: onOpenEntry,
                    actions: actions ?? LibraryEntryActions.none,
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}
