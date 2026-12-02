// Whether any section of the Files & Media Home's Overview has something to show (DESIGN_SYSTEM
// §10.3: "If everything is empty, Home shows one empty state"). The empty card shows exactly when
// none does (owner 2026-12-03): counting the library's files instead left Home blank after an
// import that no section shows.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart';
import '../filters/filter_providers.dart';
import '../filters/library_filters.dart';
import '../organise/organise_providers.dart';
import 'home_projects.dart';
import 'photos_tray.dart';

/// Which of the Overview's own sections the app supplied (each hides itself when it has nothing).
typedef HomeOverviewSections = ({
  bool videos,
  bool photosTray,
  bool documents,
  bool favourites,
  bool recents,
  bool projects,
  bool folders,
});

/// True when one of the supplied [HomeOverviewSections] has something to show. Continue watching,
/// Video playlists and linked folders come from the library state and are checked by the Home.
final homeOverviewHasContentProvider = Provider.autoDispose.family<bool, HomeOverviewSections>((ref, sections) {
  bool entries(LibraryFilter filter) => !ref.watch(libraryFilterEntriesProvider((filter: filter, subFilter: null))).isEmpty;
  if (sections.videos && entries(LibraryFilter.videos)) return true;
  if (sections.documents && entries(LibraryFilter.documents)) return true;
  if (sections.photosTray && ref.watch(photosTrayProvider(photosTrayLimit)).isNotEmpty) return true;
  if (sections.projects && ref.watch(homeProjectsProvider).isNotEmpty) return true;
  if (sections.favourites && ref.watch(favouritesProvider).isNotEmpty) return true;
  if (sections.recents && ref.watch(recentFileOpensProvider).isNotEmpty) return true;
  if (sections.folders) {
    if (ref.watch(libraryChildFoldersProvider(null)).isNotEmpty) return true;
    if (ref.watch(recentlyDeletedProvider).isNotEmpty) return true;
  }
  return false;
}, name: 'homeOverviewHasContentProvider');
