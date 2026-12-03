// OWNER: INT-101
//
// Public barrel of dovo_library's core (lib/src/core; ARCH v1.2 §4.3, §5): item model,
// classifier, library.db, Dovo folders and Recently deleted, references, import, inbox, organise,
// file actions and desktop discovery. Pure Dart. Each directory has one public entry file owned by its ticket, which
// re-exports that ticket's public files, so this barrel never changes after INT-101. Fakes are in
// `core_testing.dart`.

library;

export 'src/core/actions/actions.dart';
export 'src/core/classify/classify.dart';
export 'src/core/db/db.dart';
export 'src/core/desktop/desktop.dart';
export 'src/core/import/import.dart';
export 'src/core/inbox/inbox.dart';
export 'src/core/model/document_item.dart';
export 'src/core/model/file_entry.dart';
export 'src/core/model/file_kind.dart';
export 'src/core/model/ids.dart';
export 'src/core/model/media_badges.dart';
export 'src/core/model/media_format.dart';
export 'src/core/model/media_item.dart';
export 'src/core/model/photo_grid_item.dart';
export 'src/core/model/media_ref_bridge.dart';
export 'src/core/model/source_hint.dart';
export 'src/core/organise/organise.dart';
export 'src/core/refs/refs.dart';
export 'src/core/store/store.dart';
