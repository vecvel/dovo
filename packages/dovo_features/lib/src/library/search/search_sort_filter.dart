// The open search's Sort and filter (owner 2026-11-25): the filter button after the search field
// opens the every-file view's choices in the same chip sheet as the tabs' Sort and filter: Sort by
// (Newest, Oldest, Name, Size) and Type (All types, Videos, Photos, Documents, Other: audio and
// other files) as capsule chips, then Reset and Done. A tap applies at once and the sheet stays
// open for the other section; the type also narrows the name search's hits. While a choice other than Newest and
// All types is on, the button carries the search row's neutral dot. Closing the search resets both.

import 'dart:async';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../filters/sort_filter_sheet.dart' show HomeSortFilterSection;
import '../home/home_chrome.dart' show HomeSearchRowButton;
import '../tabs/all_tab.dart';
import 'name_search_controller.dart';

/// The labels and keys of the open search's Sort and filter (tests read them).
abstract final class SearchSortFilterLabels {
  /// The button's tooltip and the sheet's title.
  static const String title = 'Sort and filter';

  /// The button.
  static const Key button = ValueKey('search-filter');

  /// The button's dot while a choice is on.
  static const Key dot = ValueKey('search-filter-dot');

  /// The sheet.
  static const Key sheet = ValueKey('search-filter-sheet');

  /// The chip of [sort].
  static Key sort(LibraryAllSort sort) => ValueKey('search-filter-sort-${sort.name}');

  /// The chip of [type].
  static Key type(LibraryAllType type) => ValueKey('search-filter-type-${type.name}');

  /// Reset to newest first, every type.
  static const Key reset = ValueKey('search-filter-reset');

  /// Done.
  static const Key done = ValueKey('search-filter-done');
}

/// Whether [options] differ from the every-file view's default (newest first, every type).
bool librarySearchOptionsChanged(LibraryAllKey options) => options != libraryAllDefaultOptions;

/// Applies [options] to the every-file view and, for its type, to the name search's hits.
void setLibrarySearchOptions(WidgetRef ref, LibraryAllKey options) {
  final previous = ref.read(libraryAllOptionsProvider);
  if (previous == options) return;
  ref.read(libraryAllOptionsProvider.notifier).state = options;
  if (previous.type != options.type) {
    unawaited(ref.read(nameSearchControllerProvider.notifier).setKinds(options.type.kinds));
  }
}

/// Opens the open search's Sort and filter sheet.
Future<void> showLibrarySearchFilterSheet(BuildContext context) => showDovoSheet<void>(
      context,
      title: SearchSortFilterLabels.title,
      builder: (context) => const LibrarySearchFilterSheet(),
    );

/// The open search's Sort and filter button ([HomeSearchRowButton]), with the dot while a choice
/// other than the default is on.
class LibrarySearchFilterButton extends ConsumerWidget {
  /// The button.
  const LibrarySearchFilterButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(libraryAllOptionsProvider);
    final changed = librarySearchOptionsChanged(options);
    return HomeSearchRowButton(
      key: SearchSortFilterLabels.button,
      icon: DovoIcons.filter,
      tooltip: SearchSortFilterLabels.title,
      semanticLabel: changed
          ? '${SearchSortFilterLabels.title}: ${options.sort.label}, ${options.type.label}'
          : SearchSortFilterLabels.title,
      dot: changed,
      dotKey: SearchSortFilterLabels.dot,
      onPressed: () => showLibrarySearchFilterSheet(context),
    );
  }
}

/// The sheet's content, laid out as every sort-and-filter sheet: a Sort by section and a Type
/// section of capsule chips, then Reset and Done. A tap applies at once.
class LibrarySearchFilterSheet extends ConsumerWidget {
  /// The sheet.
  const LibrarySearchFilterSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(libraryAllOptionsProvider);
    return Column(
      key: SearchSortFilterLabels.sheet,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                HomeSortFilterSection('Sort by', [
                  for (final sort in LibraryAllSort.values)
                    DovoChoiceChip(
                      key: SearchSortFilterLabels.sort(sort),
                      label: sort.label,
                      selected: sort == options.sort,
                      onTap: () => setLibrarySearchOptions(ref, (sort: sort, type: options.type)),
                    ),
                ]),
                HomeSortFilterSection('Type', [
                  for (final type in LibraryAllType.values)
                    DovoChoiceChip(
                      key: SearchSortFilterLabels.type(type),
                      label: type.label,
                      selected: type == options.type,
                      onTap: () => setLibrarySearchOptions(ref, (sort: options.sort, type: type)),
                    ),
                ]),
              ],
            ),
          ),
        ),
        const SizedBox(height: DovoSpacing.lg),
        Row(
          children: [
            DovoButton.text(
              key: SearchSortFilterLabels.reset,
              label: 'Reset',
              onPressed: librarySearchOptionsChanged(options)
                  ? () => setLibrarySearchOptions(ref, libraryAllDefaultOptions)
                  : null,
            ),
            const Spacer(),
            DovoButton.primary(
              key: SearchSortFilterLabels.done,
              label: 'Done',
              onPressed: () => Navigator.of(context).maybePop(),
            ),
          ],
        ),
      ],
    );
  }
}
