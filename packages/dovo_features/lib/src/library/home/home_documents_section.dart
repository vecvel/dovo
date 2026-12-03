// The Overview's Documents section (DESIGN_SYSTEM §10.3 #6, Files Home only): the newest
// Dovo documents as a grouped list (type tile, name, size), with See all opening the
// Documents tab. It draws nothing when there are no documents, so Home never shows an empty
// section.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart';
import '../filters/filter_providers.dart';
import '../filters/library_filters.dart';
import '../library_widgets.dart';
import 'home_tabs.dart';

/// The Documents section of the Overview.
class HomeDocumentsSection extends ConsumerWidget {
  /// The section; [onOpenEntry] opens a document, [limit] rows at most; [actions] give the rows
  /// the same ⋯ menu as the Documents tab.
  const HomeDocumentsSection({super.key, required this.onOpenEntry, this.actions, this.limit = 5});

  /// Opens a document in its viewer.
  final LibraryEntryOpen onOpenEntry;

  /// The rows' menu actions (the app's own, as on the tabs); without them a row offers Open only.
  final LibraryEntryActions? actions;

  /// How many documents are listed.
  final int limit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entries = ref.watch(libraryFilterEntriesProvider((filter: LibraryFilter.documents, subFilter: null)));
    if (entries.isEmpty) return const SizedBox.shrink(key: ValueKey('home-documents-hidden'));
    final shown = [
      for (var i = 0; i < entries.length && i < limit; i++)
        if (entries.at(i) case final entry?) entry,
    ];
    return Column(
      key: const ValueKey('home-documents'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          'Documents',
          prominent: true,
          action: DovoButton.text(
            key: const ValueKey('home-documents-see-all'),
            label: 'See all',
            size: DovoButtonSize.sm,
            onPressed: () => const HomeTabRequestNotification(HomeTab.documents).dispatch(context),
          ),
        ),
        DovoLibraryGroup(
          children: [
            for (final entry in shown)
              LibraryEntryRow(entry: entry, actions: actions ?? LibraryEntryActions(onOpen: onOpenEntry)),
          ],
        ),
      ],
    );
  }
}
