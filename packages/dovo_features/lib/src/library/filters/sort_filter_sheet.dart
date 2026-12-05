// The Files Home's "Sort and filter" (owner request 2026-11-22): the square button beside the
// search field opens a bottom sheet for the CURRENT tab (Cinema B kit sheet: top radius 24,
// grabber, capsule chips on 44 pt targets, a red primary Done). Every tab sorts by Newest, Oldest,
// Name or Size; Videos filter by Favourites, Unwatched and length, Photos by Favourites, album
// and year, Documents by type. Changes apply as they are tapped. While a filter is on, the button
// carries a neutral white dot and the tab shows one dismissible "Filtered: …" capsule. The Home
// tab has nothing to sort, so the button is hidden there.

import 'package:dovo_library/native.dart' show SystemPhotoAlbum;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../home/home_chrome.dart' show HomeSearchRowButton;
import '../home/home_tabs.dart';
import '../photos/photos_tab_providers.dart';
import '../photos/photos_tab_widgets.dart' show selectPhotoAlbum;
import 'home_tab_options.dart';
import 'library_filters.dart';

/// The labels and keys of the Sort and filter controls (tests read them).
abstract final class HomeSortFilterLabels {
  /// The button's tooltip and the sheet's title.
  static const String title = 'Sort and filter';

  /// The button.
  static const Key button = ValueKey('home-filter');

  /// The button's dot while a filter is on.
  static const Key dot = ValueKey('home-filter-dot');

  /// The tab's "Filtered: …" capsule.
  static const Key capsule = ValueKey('home-filter-capsule');

  /// The sheet.
  static const Key sheet = ValueKey('sort-filter-sheet');

  /// The sheet's Done.
  static const Key done = ValueKey('sort-filter-done');

  /// The sheet's Reset.
  static const Key reset = ValueKey('sort-filter-reset');

  /// The chip of [sort].
  static Key sort(LibraryAllSort sort) => ValueKey('sort-filter-sort-${sort.name}');
}

/// Whether [tab] has a Sort and filter sheet (every library tab but Home).
bool homeTabSortable(HomeTab tab) => tab != HomeTab.home;

/// The filters on in [tab], as the capsule names them: the Photos album first, then the sheet's
/// filters in sheet order.
List<String> homeTabFilterLabels(WidgetRef ref, HomeTab tab) {
  final options = ref.watch(homeTabOptionsProvider(tab));
  return [
    if (tab == HomeTab.photos)
      if (_albumLabel(ref) case final album?) album,
    ...options.filterLabels,
  ];
}

/// Turns every filter of [tab] off (its sort stays).
void clearHomeTabFilters(WidgetRef ref, HomeTab tab) {
  final options = ref.read(homeTabOptionsProvider(tab));
  ref.read(homeTabOptionsProvider(tab).notifier).set(options.withoutFilters());
  if (tab == HomeTab.photos && ref.read(effectivePhotoAlbumProvider) is! AllPhotosSelection) {
    selectPhotoAlbum(ref, PhotoAlbumSelection.all);
  }
}

String? _albumLabel(WidgetRef ref) {
  switch (ref.watch(effectivePhotoAlbumProvider)) {
    case AllPhotosSelection():
      return null;
    case FavouritePhotosSelection():
      return 'Favourites';
    case DovoFolderSelection(:final id):
      for (final folder in ref.watch(dovoPhotoFoldersProvider)) {
        if (folder.id == id) return folder.name;
      }
      return 'Album';
    case SystemAlbumSelection(:final albumId):
      for (final album in ref.watch(systemPhotoAlbumsProvider).value ?? const <SystemPhotoAlbum>[]) {
        if (album.albumId == albumId) return album.title;
      }
      return 'Album';
  }
}

/// Opens the Sort and filter sheet of [tab].
Future<void> showHomeSortFilterSheet(BuildContext context, HomeTab tab) => showDovoSheet<void>(
      context,
      isScrollControlled: false,
      title: HomeSortFilterLabels.title,
      builder: (context) => HomeSortFilterSheet(tab: tab),
    );

/// The square Sort and filter button of the search row ([HomeSearchRowButton]) for the current
/// [tab], with its neutral dot while one of its filters is on.
class HomeSortFilterButton extends ConsumerWidget {
  const HomeSortFilterButton({super.key, required this.tab});

  /// The tab it sorts and filters.
  final HomeTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final filters = homeTabFilterLabels(ref, tab).length;
    return HomeSearchRowButton(
      key: HomeSortFilterLabels.button,
      icon: DovoIcons.filter,
      tooltip: HomeSortFilterLabels.title,
      semanticLabel: filters == 0
          ? '${HomeSortFilterLabels.title}: ${tab.label}'
          : '${HomeSortFilterLabels.title}: ${tab.label}, ${filters == 1 ? '1 filter' : '$filters filters'} on',
      dot: filters > 0,
      dotKey: HomeSortFilterLabels.dot,
      onPressed: () => showHomeSortFilterSheet(context, tab),
    );
  }
}

/// The tab's one "Filtered: Favourites ×" capsule while any filter of [tab] is on; tapping it
/// turns the filters off.
class HomeFilterCapsule extends ConsumerWidget {
  const HomeFilterCapsule({super.key, required this.tab});

  /// The tab.
  final HomeTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final labels = homeTabFilterLabels(ref, tab);
    if (labels.isEmpty) return const SizedBox.shrink();
    final text = 'Filtered: ${labels.join(', ')}';
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: DovoPressable.builder(
        key: HomeSortFilterLabels.capsule,
        onTap: () => clearHomeTabFilters(ref, tab),
        tooltip: 'Clear filters',
        semanticLabel: '$text. Clear filters',
        // A 32 pt capsule centred in a 44 pt target.
        builder: (context, state) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
          child: Center(
            widthFactor: 1,
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsetsDirectional.fromSTEB(12, 5, 8, 5),
              decoration: ShapeDecoration(
                color: state.pressed ? DovoColors.surfaceElevatedHigher : DovoColors.surfaceElevated,
                shape: DovoDepth.shape(DovoRadius.capsuleAll),
              ),
              foregroundDecoration:
                  DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.capsuleAll),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.caption
                          .copyWith(color: DovoColors.textPrimary, fontWeight: FontWeight.w500),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const DovoIcon(DovoIcons.close, size: 15, color: DovoColors.textSecondary),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The sheet's content for [tab]: Sort by, then the tab's filters, then Reset and Done.
class HomeSortFilterSheet extends ConsumerWidget {
  const HomeSortFilterSheet({super.key, required this.tab});

  /// The tab.
  final HomeTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(homeTabOptionsProvider(tab));
    void set(HomeTabOptions next) => ref.read(homeTabOptionsProvider(tab).notifier).set(next);
    final filtered = homeTabFilterLabels(ref, tab).isNotEmpty;
    // The choices scroll; Reset and Done stay pinned under them (DovoSheetBody).
    return DovoSheetBody(
      key: HomeSortFilterLabels.sheet,
      actions: [
        HomeSortFilterActions(
          resetKey: HomeSortFilterLabels.reset,
          doneKey: HomeSortFilterLabels.done,
          onReset: filtered || options.sort != LibraryAllSort.newest
              ? () {
                  clearHomeTabFilters(ref, tab);
                  set(const HomeTabOptions());
                }
              : null,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          HomeSortFilterSection('Sort by', [
            for (final sort in LibraryAllSort.values)
              DovoChoiceChip(
                key: HomeSortFilterLabels.sort(sort),
                label: sort.label,
                selected: sort == options.sort,
                onTap: () => set(options.copyWith(sort: sort)),
              ),
          ]),
          ...switch (tab) {
            HomeTab.videos => _videoFilters(options, set),
            HomeTab.photos => _photoFilters(ref, options, set),
            HomeTab.documents => _documentFilters(options, set),
            HomeTab.home => const <Widget>[],
          },
        ],
      ),
    );
  }

  static Widget _toggle(String key, String label, bool on, VoidCallback onTap) => DovoChoiceChip(
        key: ValueKey(key),
        label: label,
        selected: on,
        onTap: onTap,
      );

  List<Widget> _videoFilters(HomeTabOptions options, ValueChanged<HomeTabOptions> set) => [
        HomeSortFilterSection('Show', [
          _toggle('sort-filter-favourites', 'Favourites only', options.favouritesOnly,
              () => set(options.copyWith(favouritesOnly: !options.favouritesOnly))),
          _toggle('sort-filter-unwatched', 'Unwatched', options.unwatchedOnly,
              () => set(options.copyWith(unwatchedOnly: !options.unwatchedOnly))),
        ]),
        HomeSortFilterSection('Length', [
          for (final length in VideoLengthFilter.values)
            _toggle('sort-filter-length-${length.name}', length.label, options.length == length,
                () => set(options.copyWith(length: length))),
        ]),
      ];

  List<Widget> _photoFilters(WidgetRef ref, HomeTabOptions options, ValueChanged<HomeTabOptions> set) {
    final album = ref.watch(effectivePhotoAlbumProvider);
    final folders = ref.watch(dovoPhotoFoldersProvider);
    final albums = ref.watch(systemPhotoAlbumsProvider).value ?? const <SystemPhotoAlbum>[];
    final years = ref.watch(photosYearsProvider);
    void pick(PhotoAlbumSelection selection) => selectPhotoAlbum(ref, selection);
    return [
      HomeSortFilterSection('Show', [
        _toggle('photos-album-all', 'All photos', !options.favouritesOnly,
            () => set(options.copyWith(favouritesOnly: false))),
        _toggle('photos-album-favourites', 'Favourites', options.favouritesOnly,
            () => set(options.copyWith(favouritesOnly: true))),
      ]),
      if (folders.isNotEmpty || albums.isNotEmpty)
        HomeSortFilterSection('Album', [
          _toggle('photos-album-every', 'Every album', album is AllPhotosSelection || album is FavouritePhotosSelection,
              () => pick(PhotoAlbumSelection.all)),
          for (final f in folders)
            _toggle('photos-album-${f.id.value}', f.name, album == DovoFolderSelection(f.id),
                () => pick(DovoFolderSelection(f.id))),
          for (final a in albums)
            _toggle('photos-album-system-${a.albumId}', a.title, album == SystemAlbumSelection(a.albumId),
                () => pick(SystemAlbumSelection(a.albumId))),
        ]),
      if (years.length > 1 || options.year != null)
        HomeSortFilterSection('Year', [
          _toggle(
              'sort-filter-year-any', 'Any year', options.year == null, () => set(options.copyWith(clearYear: true))),
          for (final year in years)
            _toggle('sort-filter-year-$year', '$year', options.year == year, () => set(options.copyWith(year: year))),
        ]),
    ];
  }

  List<Widget> _documentFilters(HomeTabOptions options, ValueChanged<HomeTabOptions> set) => [
        HomeSortFilterSection('Type', [
          for (final kind in documentSubFilters)
            _toggle(
                'documents-sub-${kind?.code ?? 'all'}',
                documentSubFilterLabel(kind),
                options.documentKind == kind,
                () => set(
                    kind == null ? options.copyWith(clearDocumentKind: true) : options.copyWith(documentKind: kind))),
        ]),
      ];
}

/// The pinned footer of a sort-and-filter sheet: Reset ([onReset] null when nothing is changed)
/// and Done, which closes the sheet.
class HomeSortFilterActions extends StatelessWidget {
  const HomeSortFilterActions({super.key, required this.resetKey, required this.doneKey, required this.onReset});

  final Key resetKey;
  final Key doneKey;
  final VoidCallback? onReset;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          DovoButton.text(key: resetKey, label: 'Reset', onPressed: onReset),
          const Spacer(),
          DovoButton.primary(key: doneKey, label: 'Done', onPressed: () => Navigator.of(context).maybePop()),
        ],
      );
}

/// A sheet section: a header over its capsule chips (every sort-and-filter sheet uses it).
class HomeSortFilterSection extends StatelessWidget {
  const HomeSortFilterSection(this.title, this.chips, {super.key});

  final String title;
  final List<Widget> chips;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      label: title,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: DovoSpacing.md, bottom: DovoSpacing.xs),
            child: ExcludeSemantics(child: Text(title, style: DovoTextStyles.headline)),
          ),
          DovoChipGroup(children: chips),
        ],
      ),
    );
  }
}
