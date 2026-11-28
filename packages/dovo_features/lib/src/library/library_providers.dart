import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'library_controller.dart';

final libraryControllerProvider = NotifierProvider<LibraryController, LibraryState>(LibraryController.new);

/// One level of a folder; invalidate it to re-read the disk.
final folderListingProvider = FutureProvider.autoDispose.family<DirectoryListing, String>(
  (ref, path) => LibraryRepository.browseDirectory(path),
);

/// Items of a video playlist in order; null when no video playlist has that name.
final videoPlaylistItemsProvider = Provider.autoDispose.family<List<MediaRef>?, String>((ref, name) {
  ref.watch(libraryControllerProvider.select((s) => s.videoPlaylistRevision));
  final controller = ref.read(libraryControllerProvider.notifier);
  return controller.hasVideoPlaylist(name) ? controller.videoPlaylistItems(name) : null;
});
