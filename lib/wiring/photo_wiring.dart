// The photo editor's wiring (dovo_photo). The video editor's launcher routes the photo intents
// and Still Photo Mode lives in another media package, so the app root joins them here:
//
// * [photoEditorOpenerProvider]: the launcher's photo intents push Still Photo Mode on their photos.
// * [photoEngineSupportedProvider]: the photo tray hides every tool on a device whose editor
//   engine can't run (stills render through it).
// * [imageEngineProvider]: the image engine over the core linked into the app.
// * [keepRecentColours]: the colours picked last in the photo tools' colour rows, kept in a small
//   JSON file (as the PDF tools keep their added colours) so they are there after a restart.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Color;

import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoRecentColors;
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

/// Keeps [recents] in [file]: the colours saved there (newest first, ARGB) come back after any
/// picked since, and every change is written back. A missing or broken file starts empty.
Future<void> keepRecentColours(DovoRecentColors recents, File file) async {
  try {
    final list = jsonDecode(await file.readAsString());
    if (list is List) recents.restore([for (final v in list) if (v is int) Color(v)]);
  } on Object {
    // No file yet, or one that isn't ours.
  }
  // One write at a time, in order, so the file ends with the last list.
  var writing = Future<void>.value();
  recents.addListener(() {
    final colours = jsonEncode([for (final c in recents.value) c.toARGB32()]);
    writing = writing.then((_) async {
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(colours, flush: true);
      } on Object {
        // The colours stay in memory for this run.
      }
    });
  });
}
