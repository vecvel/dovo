/// The Files & Media Home pieces the app wires at its root: the library store, imports and
/// incoming files, file actions, the tabs and their sections, the photo viewer, thumbnails,
/// organising, selection and Settings › Library storage. Entry point:
/// `package:dovo_features/files_home.dart`.
///
/// `dovo_features` never imports the app or editor packages; the app overrides the providers and
/// connects the handlers exported here.
library;

export 'src/library/desktop/desktop_sidebar.dart' show DesktopPhotoSidebarPane;
export 'src/library/file_actions/file_actions.dart';
export 'src/library/files/library_store_providers.dart';
export 'src/library/filters/entry_widgets.dart' show LibraryEntryActions;
export 'src/library/filters/filter_providers.dart' show linkedDocumentsProvider;
export 'src/library/filters/library_filters.dart';
export 'src/library/home/home_documents_section.dart';
export 'src/library/home/home_videos_section.dart';
export 'src/library/home/photos_tray.dart';
export 'src/library/import/device_import.dart';
export 'src/library/import/import_pickers.dart';
export 'src/library/import/import_providers.dart';
export 'src/library/import/incoming_intents.dart';
export 'src/library/library_widgets.dart' show DovoLibraryFrameScope;
export 'src/library/organise/organise_providers.dart';
export 'src/library/organise/organise_widgets.dart';
export 'src/library/photo_viewer/photo_viewer_actions.dart';
export 'src/library/photo_viewer/photo_viewer_entry.dart' show PhotoViewerEntry, photoMimeTypeOf;
export 'src/library/photo_viewer/photo_viewer_screen.dart';
export 'src/library/photos/photos_tab_providers.dart' show readDovoPhotos;
export 'src/library/search/library_search_field.dart';
export 'src/library/selection/device_actions.dart' show deviceSelectionGroup;
export 'src/library/selection/selection_bar.dart';
export 'src/library/sources/desktop_photos_source.dart' show desktopPlatformFor;
export 'src/library/tabs/all_tab.dart';
export 'src/library/tabs/documents_tab.dart';
export 'src/library/tabs/folders_tab.dart';
export 'src/library/tabs/photos_tab.dart';
export 'src/library/tabs/videos_tab.dart';
export 'src/library/thumbs/thumbnail_providers.dart';
export 'src/library/thumbs/thumbnail_service.dart' show ThumbnailService, VideoFrameFallback;
export 'src/more/settings/sections/library_storage_section.dart';
export 'src/more/tools/storage_inventory.dart' show storageSignatureStoreProvider;
