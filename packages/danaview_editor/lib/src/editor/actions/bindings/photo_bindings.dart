// OWNER: VED-01
//
// The Still Photo Mode actions of the timeline (merged by wiring/action_bindings.dart, ARCH v1.2
// §4.4). Still Photo Mode itself is a separate screen opened by EditorLauncher's photo intents
// (VED-01), with its own tray and top bar, so it binds no timeline action. `photoToVideo` (VED-14)
// and `batchEditPhotos` (VED-12) add their bindings here; `editPhoto` (open a selected image clip's
// photo in Still Photo Mode) is wired by INT-105 with the library bridges. While
// `DANAVIEW_PHOTO_EDITOR` is off, wiring/action_bindings.dart hides all three.

import '../../contracts/action_binding.dart';

/// The photo actions of the timeline, merged after the AI Studio files. None yet (see above).
List<EditorActionBinding> get photoBindings => const <EditorActionBinding>[];
