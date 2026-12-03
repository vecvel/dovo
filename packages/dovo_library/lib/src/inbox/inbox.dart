// The public entry of lib/src/inbox/: Open with Dovo (photos and
// documents imported and opened in their viewer, everything else played as in 1.1) and the iOS
// Share Extension inbox (the port over the App Group, the importer run on launch and foreground,
// and the folder-list snapshot the extension's picker reads).

/// The public entry of lib/src/inbox/: Open with Dovo and the Share Extension inbox.
library;

export 'folder_snapshot.dart';
export 'inbox_importer.dart';
export 'inbox_port.dart';
export 'incoming_open.dart';
