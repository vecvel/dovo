// OWNER: HOM-11
//
// The Home's side of the photo viewer (dovo_photo): the library port filled with the Home's
// providers, thumbnails and file flows, and [openPhotoViewer], which the Photos tab, the Recent
// photos tray, links and Nearby share call.

import 'dart:async';

import 'package:dovo_library/core.dart';
import 'package:dovo_photo/viewer.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../more/tools/dovo_media_info_screen.dart' show openMediaInfo;
import '../../share/wifi_share_entries.dart' show wifiSharePhotoMenu;
import '../file_actions/file_action_providers.dart';
import '../file_actions/file_action_runner.dart';
import '../files/library_store_providers.dart';
import '../home/home_callbacks.dart';
import '../import/import_providers.dart';
import '../organise/organise_providers.dart';
import '../sources/system_photos_source.dart';
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart';

/// The library as the Home's photo viewer sees it.
final PhotoLibraryPort filesHomePhotoLibrary = PhotoLibraryPort(
  store: libraryStoreProvider,
  revision: libraryRevisionProvider,
  systemPhotos: systemPhotoLibraryProvider,
  imports: importServiceProvider,
  organiser: libraryOrganiserProvider,
  isFavourite: isFavouriteProvider.call,
  recordOpen: recordLibraryOpenProvider,
  fileActionsReady: libraryFileActionsProvider.select((actions) => actions != null),
  thumbnail: _thumbnail,
  fileMenu: _fileMenu,
  shareMenu: wifiSharePhotoMenu,
  openMediaInfo: openMediaInfo,
);

/// Opens [photos] at [index] in the photo viewer. [onEditPhoto] defaults to the Home's
/// (`HomeCallbacksScope`) callback at [context]; [extraMenu] adds rows to the ⋯ menu (a linked
/// photo's Save to Dovo).
Future<void> openPhotoViewer(
  BuildContext context,
  List<PhotoGridItem> photos,
  int index, {
  ValueChanged<PhotoMediaItem>? onEditPhoto,
  PhotoViewerExtraMenu? extraMenu,
}) {
  if (photos.isEmpty) return Future<void>.value();
  return pushPhotoViewer(
    context,
    photos,
    index,
    library: filesHomePhotoLibrary,
    onEditPhoto: onEditPhoto ?? HomeCallbacksScope.of(context).onEditPhoto,
    extraMenu: extraMenu,
  );
}

Widget _thumbnail(PhotoGridItem item, {Key? key, required Widget placeholder}) => LibraryThumbnail(
      key: key,
      itemId: item.id.value,
      source: item.thumbSource,
      modifiedAt: item.modifiedAt,
      sizeClass: ThumbSizeClass.l,
      fit: BoxFit.contain,
      placeholder: placeholder,
    );

/// Copy to… always, Save to Photos where the platform can.
List<DovoMenuEntry> _fileMenu(BuildContext context, WidgetRef ref, PhotoMediaItem Function() photo) {
  final port = ref.read(fileOutPortProvider);
  final canPhotos = port != null && port.capabilities.canSaveToPhotos;
  return [
    DovoMenuItem(
      label: fileActionLabel(FileAction.copyTo),
      icon: fileActionIcon(FileAction.copyTo),
      onTap: () => unawaited(runFileAction(context, ref, FileAction.copyTo, [photo()])),
    ),
    if (canPhotos)
      DovoMenuItem(
        label: fileActionLabel(FileAction.saveToPhotos),
        icon: fileActionIcon(FileAction.saveToPhotos),
        onTap: () => unawaited(runFileAction(context, ref, FileAction.saveToPhotos, [photo()])),
      ),
  ];
}
