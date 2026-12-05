// The photo editor's wiring (dovo_photo). The video editor's launcher routes the photo intents
// and Still Photo Mode lives in another media package, so the app root joins them here:
//
// * [photoEditorOpenerProvider]: the launcher's photo intents push Still Photo Mode on their photos.
// * [photoEngineSupportedProvider]: the photo tray hides every tool on a device whose editor
//   engine can't run (stills render through it).
// * [imageEngineProvider]: the image engine over the core linked into the app.

import 'package:dovo_video/editor.dart' show EditorMediaRef, editorCapabilitiesProvider, photoEditorOpenerProvider;
import 'package:dovo_photo/editor.dart' show PhotoEditorItem, PhotoEditorSession, imageEngineProvider, photoEngineSupportedProvider, pushPhotoEditor;
import 'package:dovo_render/bridge.dart' show FfiImageEngine;
import 'package:flutter_riverpod/misc.dart' show Override;

/// The photo editor's overrides of the app root.
List<Override> photoEditorOverrides() => [
      photoEditorOpenerProvider.overrideWithValue(
        (context, photos) => pushPhotoEditor(context, PhotoEditorSession(photos: [for (final p in photos) photoEditorItemOf(p)])),
      ),
      photoEngineSupportedProvider.overrideWith((ref) => ref.watch(editorCapabilitiesProvider).value?.supported),
      imageEngineProvider.overrideWith((ref) => FfiImageEngine.load()),
    ];

/// [ref] as an item of Still Photo Mode.
PhotoEditorItem photoEditorItemOf(EditorMediaRef ref) => PhotoEditorItem(
      pathOrUri: ref.pathOrUri,
      displayName: ref.displayName,
      libraryId: ref.libraryId,
      width: ref.width,
      height: ref.height,
    );
