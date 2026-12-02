// The sort and filters of the Files Home's tabs (owner request 2026-11-22): what the "Sort and
// filter" sheet sets and the Videos, Photos and Documents tabs read. Each tab keeps its own
// options for the app's lifetime. The sorts are the All grid's orders (Newest, Oldest, Name) plus
// Size; the filters are the ones the library can answer: Videos (Favourites, Unwatched, length),
// Photos (Favourites, Year; the album lives in the Photos tab's memory) and Documents (the type).

import 'package:dovo_library/dovo_library.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart';
import '../home/home_tabs.dart';
import '../tabs/all_tab.dart' show LibraryAllSort;
import 'filter_providers.dart';
import 'library_filters.dart';

export '../tabs/all_tab.dart' show LibraryAllSort;

/// The Videos tab's length filter.
enum VideoLengthFilter {
  /// Every length.
  any('Any length', null, null),

  /// Shorter than a minute.
  short('Under 1 min', null, 60 * 1000000),

  /// Longer than ten minutes.
  long('Over 10 min', 600 * 1000000, null);

  const VideoLengthFilter(this.label, this.minUs, this.maxUs);

  /// The chip label.
  final String label;

  /// The shortest length shown (µs), or null.
  final int? minUs;

  /// The length shown videos stay under (µs), or null.
  final int? maxUs;
}

/// One tab's sort and filters.
@immutable
final class HomeTabOptions {
  /// Options; the defaults sort newest first and filter nothing.
  const HomeTabOptions({
    this.sort = LibraryAllSort.newest,
    this.favouritesOnly = false,
    this.unwatchedOnly = false,
    this.length = VideoLengthFilter.any,
    this.year,
    this.documentKind,
  });

  /// The order.
  final LibraryAllSort sort;

  /// Starred items only (Videos, Photos).
  final bool favouritesOnly;

  /// Videos never opened in Dovo only.
  final bool unwatchedOnly;

  /// The video length (Videos).
  final VideoLengthFilter length;

  /// The year photos were taken (Photos), or null for every year.
  final int? year;

  /// The document type (Documents), or null for every type.
  final DocumentKind? documentKind;

  /// The labels of the filters that are on, in sheet order (the sort is no filter).
  List<String> get filterLabels => [
        if (favouritesOnly) 'Favourites',
        if (unwatchedOnly) 'Unwatched',
        if (length != VideoLengthFilter.any) length.label,
        if (year case final year?) '$year',
        if (documentKind case final kind?) documentSubFilterLabel(kind),
      ];

  /// The same sort with every filter off.
  HomeTabOptions withoutFilters() => HomeTabOptions(sort: sort);

  /// A copy; [clearYear] and [clearDocumentKind] turn those filters off.
  HomeTabOptions copyWith({
    LibraryAllSort? sort,
    bool? favouritesOnly,
    bool? unwatchedOnly,
    VideoLengthFilter? length,
    int? year,
    bool clearYear = false,
    DocumentKind? documentKind,
    bool clearDocumentKind = false,
  }) =>
      HomeTabOptions(
        sort: sort ?? this.sort,
        favouritesOnly: favouritesOnly ?? this.favouritesOnly,
        unwatchedOnly: unwatchedOnly ?? this.unwatchedOnly,
        length: length ?? this.length,
        year: clearYear ? null : year ?? this.year,
        documentKind: clearDocumentKind ? null : documentKind ?? this.documentKind,
      );

  @override
  bool operator ==(Object other) =>
      other is HomeTabOptions &&
      other.sort == sort &&
      other.favouritesOnly == favouritesOnly &&
      other.unwatchedOnly == unwatchedOnly &&
      other.length == length &&
      other.year == year &&
      other.documentKind == documentKind;

  @override
  int get hashCode => Object.hash(sort, favouritesOnly, unwatchedOnly, length, year, documentKind);
}

/// The options of each tab, kept for the app's lifetime.
final homeTabOptionsProvider = NotifierProvider.family<_HomeTabOptionsNotifier, HomeTabOptions, HomeTab>(
  _HomeTabOptionsNotifier.new,
);

class _HomeTabOptionsNotifier extends Notifier<HomeTabOptions> {
  _HomeTabOptionsNotifier(this.tab);

  final HomeTab tab;

  @override
  HomeTabOptions build() => const HomeTabOptions();

  void set(HomeTabOptions value) => state = value;
}

/// The Dovo videos for [options]: its sort, Favourites, Unwatched and length (empty without a
/// store). The default options are exactly the `Videos` filter list.
final libraryVideosProvider = Provider.family<LibraryEntryPages, HomeTabOptions>((ref, options) {
  if (options == const HomeTabOptions()) {
    return ref.watch(libraryFilterEntriesProvider((filter: LibraryFilter.videos, subFilter: null)));
  }
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return LibraryEntryPages.empty();
  ref.watch(libraryRevisionProvider);
  return LibraryEntryPages(
    store.reader,
    EntryQuery(
      kinds: LibraryFilter.videos.kinds,
      favouritesOnly: options.favouritesOnly,
      unopenedOnly: options.unwatchedOnly,
      minDurationUs: options.length.minUs,
      maxDurationUs: options.length.maxUs,
      sort: options.sort.entrySortKey,
      descending: options.sort.descending,
    ),
  );
});

/// The Dovo documents for a sort and type (empty without a store). Newest of every type is
/// exactly the `Documents` filter list.
final libraryDocumentsProvider =
    Provider.family<LibraryEntryPages, ({LibraryAllSort sort, DocumentKind? kind})>((ref, key) {
  if (key.sort == LibraryAllSort.newest) {
    return ref.watch(libraryFilterEntriesProvider((filter: LibraryFilter.documents, subFilter: key.kind)));
  }
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return LibraryEntryPages.empty();
  ref.watch(libraryRevisionProvider);
  return LibraryEntryPages(
    store.reader,
    EntryQuery(
      kinds: LibraryFilter.documents.kinds,
      subKind: key.kind?.code,
      sort: key.sort.entrySortKey,
      descending: key.sort.descending,
    ),
  );
});
