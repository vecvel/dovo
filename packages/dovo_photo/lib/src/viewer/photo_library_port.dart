// OWNER: HOM-11
//
// What the photo viewer needs from the library and the app's file flows, as a port the app shell
// fills (ENGINE_TODO §7.2: a media package never imports the app shell). The Home's own providers
// stay in the shell; the viewer watches them through the listenables here, so a write to the
// library still shows in the viewer at once.

import 'package:dovo_library/core.dart';
import 'package:dovo_library/native.dart' show SystemPhotoLibrary;
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoMenuEntry;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

/// Draws [item]'s large thumbnail (fit inside its box), [placeholder] until it is ready.
typedef PhotoThumbnailBuilder = Widget Function(PhotoGridItem item, {Key? key, required Widget placeholder});

/// Rows of the viewer's ⋯ menu for the file of a Dovo photo (Copy to…, Save to Photos).
typedef PhotoFileMenu = List<DovoMenuEntry> Function(BuildContext context, WidgetRef ref, PhotoMediaItem Function() photo);

/// Rows of the viewer's ⋯ menu that share this photo, or all [albumLength] photos open in the viewer.
typedef PhotoShareMenu = List<DovoMenuEntry> Function(
  BuildContext context,
  WidgetRef ref, {
  required PhotoMediaItem Function() photo,
  required int albumLength,
  required List<PhotoMediaItem> Function() album,
});

/// The library, as the photo viewer sees it.
@immutable
final class PhotoLibraryPort {
  /// A port over the app shell's providers and flows.
  const PhotoLibraryPort({
    required this.store,
    required this.revision,
    required this.systemPhotos,
    required this.imports,
    required this.organiser,
    required this.isFavourite,
    required this.recordOpen,
    required this.fileActionsReady,
    required this.thumbnail,
    required this.fileMenu,
    required this.shareMenu,
    required this.openMediaInfo,
  });

  /// The open library store, or null.
  final ProviderListenable<LibraryStore?> store;

  /// Changes after every library write.
  final ProviderListenable<Object?> revision;

  /// The system photo library of this platform, or null where there is none.
  final ProviderListenable<SystemPhotoLibrary?> systemPhotos;

  /// The import service (saves new files into the library), or null.
  final ProviderListenable<ImportService?> imports;

  /// Favourites and recents, or null without a store.
  final ProviderListenable<LibraryOrganiser?> organiser;

  /// Whether the item is starred.
  final ProviderListenable<bool> Function(ItemId id) isFavourite;

  /// Records the open of a Dovo entry in Recents.
  final ProviderListenable<Future<void> Function(EntryId id)> recordOpen;

  /// Whether the library's file actions (Copy to…, Save to Photos) can run.
  final ProviderListenable<bool> fileActionsReady;

  /// The library's thumbnails.
  final PhotoThumbnailBuilder thumbnail;

  /// Copy to… and Save to Photos rows for a Dovo photo.
  final PhotoFileMenu fileMenu;

  /// Share rows (Share on Wi-Fi) for this photo or the open album.
  final PhotoShareMenu shareMenu;

  /// Opens the Media info tool on the file at path.
  final Future<void> Function(BuildContext context, String path) openMediaInfo;
}
